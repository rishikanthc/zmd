//! DOCX (WordprocessingML), written directly: a Word document whose
//! paragraphs carry named styles (Title, Heading 1–6, Body, Caption,
//! Source Code, …) so it stays editable, a zip of its parts.
//!
//!   - headings carry their resolved numbers and a bookmark, so the
//!     contents (a TOC field Word can refresh for page numbers) and
//!     cross-references link to them;
//!   - math is Office Math (`texmath`), editable in Word's equation editor;
//!   - footnotes are Word footnotes, lists are Word numbering, tables are
//!     Word tables (merged cells, a header row repeated across pages);
//!   - images come from `Options.files` and are sized to the page; a raw
//!     SVG block is an SVG picture;
//!   - fonts in `Options.fonts` are embedded (obfuscated, as Word does).
//!
//! The look is a `Theme` (faces, size, colours) that the styles part is made
//! from, plus any extra `<w:style>`s an extension needs. Extensions work as
//! in the other exporters; a component writes paragraphs (`openP`/`closeP`
//! and runs) or a framed box (`openBox`/`closeBox`, a one-cell table).
//!
//!   const out = try docx.render(arena, &doc, .{ .files = reader, .theme = .{ .body_font = "Georgia" } });

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const doc_mod = @import("../doc/root.zig");
const yaml = @import("../yaml.zig");
const core = @import("core.zig");
const zip = @import("zip.zig");
const texmath = @import("texmath.zig");
const rawFormat = @import("html.zig").rawFormat;
const widgets = @import("widgets.zig");
const highlight = @import("highlight.zig");

const Doc = doc_mod.Doc;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;

pub const Extension = core.Extension(Writer);
pub const Output = core.Output;
pub const FileReader = core.FileReader;

pub const Paper = enum { letter, a4 };

/// A face to embed: its family name and the static cuts there are.
pub const Font = struct {
    family: []const u8,
    /// What a reader without the font (or whose Word ignores embedded fonts)
    /// should get instead: Word substitutes a face of the same kind.
    kind: enum { serif, sans, mono } = .sans,
    regular: ?[]const u8 = null,
    bold: ?[]const u8 = null,
    italic: ?[]const u8 = null,
    bold_italic: ?[]const u8 = null,
};

/// What the styles part is made from. Colours are hex without `#`.
pub const Theme = struct {
    body_font: []const u8 = "Georgia",
    head_font: []const u8 = "Arial",
    mono_font: []const u8 = "Consolas",
    /// Body size, in points.
    size: f32 = 11,
    /// Line height as a multiple of the size.
    leading: f32 = 1.3,
    /// Space after a paragraph, in points.
    after: f32 = 8,
    justify: bool = false,
    /// A first-line indent instead of the space after (twips; 0: none).
    indent: u32 = 0,
    ink: []const u8 = "1A1A1A",
    soft: []const u8 = "404040",
    muted: []const u8 = "6B6B6B",
    accent: []const u8 = "1F5FAD",
    line: []const u8 = "BFBFBF",
    fill: []const u8 = "F2F2F2",
    /// Title, subtitle, then heading levels 1–6, in points.
    title_size: f32 = 26,
    subtitle_size: f32 = 14,
    heading_sizes: [6]f32 = .{ 20, 15, 12.5, 11, 11, 11 },
    heading_color: []const u8 = "1A1A1A",
    /// Weight of headings: bold or not (a semibold face is named instead).
    heading_bold: bool = true,
    /// A family to set strong text in instead of Word's bold, for the
    /// headings' face and the body's: a weight that is its own family (a
    /// "SemiBold" cut) loads as an embedded font everywhere, where Word for Mac
    /// fakes the bold of an embedded family. Empty: bold.
    head_strong_font: []const u8 = "",
    strong_font: []const u8 = "",
    /// Likewise for the body's italic and strong italic (families of their own).
    italic_font: []const u8 = "",
    strong_italic_font: []const u8 = "",
    /// Raw `<w:style>` elements appended to the styles part.
    extra_styles: []const u8 = "",
    /// Table cell shading by class (on the cell or its row): `.{ "tint", "F4F1E5" }`.
    cell_fills: []const [2][]const u8 = &.{},
};

pub const Options = struct {
    extensions: []const Extension = &.{},
    files: ?FileReader = null,
    theme: Theme = .{},
    fonts: []const Font = &.{},
    paper: Paper = .letter,
    /// Page margins, in twips (1440 = an inch).
    margin: u32 = 1296,
    /// A contents (TOC field) after the title block, by the default frame.
    toc: bool = true,
    /// Footer: "page n" centred. Set by a frame that writes its own.
    page_numbers: bool = true,
    /// The text's language (spelling and hyphenation in Word), when the
    /// document's `lang:` doesn't say.
    lang: []const u8 = "en-US",
    /// CSS for SVG figures' text (`text{font-family:…}`), put inside each.
    svg_css: []const u8 = "",
    /// Draws ```` ```mermaid ```` blocks as SVG; without one they stay code.
    diagrams: ?core.DiagramRenderer = null,
    /// Colour code: a hex colour (`7A3E9D`, no `#`) per kind of token
    /// (highlight.zig's `Kind`, in order; empty: the text's), comments in italic.
    code_colors: ?[highlight.kinds.len][]const u8 = null,
};

/// Export `d` as a .docx.
pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var w = try Writer.init(arena, d, opts);
    try w.document();
    const bytes = try w.package();
    return .{ .bytes = bytes, .warnings = (try w.out.output(d)).warnings };
}

/// Paragraph properties, in the schema's order when written.
pub const Para = struct {
    style: []const u8 = "",
    keep_next: bool = false,
    keep_lines: bool = false,
    page_break: bool = false,
    num: ?Num = null,
    /// Raw `<w:pBdr>…</w:pBdr>`, `<w:shd …/>`, `<w:tabs>…</w:tabs>`, `<w:spacing …/>`.
    border: []const u8 = "",
    shading: []const u8 = "",
    tabs: []const u8 = "",
    spacing: []const u8 = "",
    /// Left indent in twips (added to the writer's current indent).
    indent: u32 = 0,
    /// "left", "center", "right", "both".
    jc: []const u8 = "",
    /// A bookmark around the paragraph (a link target), by id.
    id: []const u8 = "",
};

pub const Num = struct { id: u32, level: u32 };

/// Run properties: the formatting of the inlines being written.
pub const Fmt = struct {
    style: []const u8 = "",
    bold: bool = false,
    italic: bool = false,
    caps: bool = false,
    strike: bool = false,
    color: []const u8 = "",
    /// Size in half-points (0: the paragraph's).
    size: u32 = 0,
    shading: []const u8 = "",
    vert: enum { baseline, superscript, subscript } = .baseline,
    mono: bool = false,
    /// In the headings' face (so bold is the heading face's strong one).
    head: bool = false,
};

/// A framed block (a one-cell table): fill, border colour and widths in
/// eighths of a point (0: no border on that side).
pub const Box = struct {
    fill: []const u8 = "",
    color: []const u8 = "BFBFBF",
    left: u32 = 0,
    top: u32 = 0,
    right: u32 = 0,
    bottom: u32 = 0,
    /// The left border's own colour, if different (an accent bar).
    left_color: []const u8 = "",
    /// Cell margins, twips.
    pad: u32 = 160,
    pad_y: u32 = 100,
};

const Media = struct { name: []const u8, data: []const u8, rid: []const u8 };
const Rel = struct { id: []const u8, kind: []const u8, target: []const u8, external: bool = false };

pub const Writer = struct {
    a: Allocator,
    doc: *const Doc,
    out: core.Sink,
    opts: Options,

    /// The formatting of the runs being written, and the current paragraph context.
    fmt: Fmt = .{},
    /// The paragraph style for body text here (a box's, a quote's).
    body_style: []const u8 = "BodyText",
    indent: u32 = 0,
    /// The list item's number, for the next paragraph opened.
    pending_num: ?Num = null,
    in_para: bool = false,
    /// The paragraph is set in the headings' face (a heading, caption, label).
    head_para: bool = false,
    /// The last paragraph was a heading: the next body paragraph opens the
    /// section (First Paragraph: no first-line indent).
    after_heading: bool = true,
    para_bookmark: ?u32 = null,
    /// The last thing in a table cell was a table (a cell must end in a paragraph).
    last_table: bool = false,
    list_depth: u32 = 0,
    /// The paragraph style for list items here (a card's), else Compact / List Body.
    list_style: []const u8 = "",

    rels: std.ArrayList(Rel) = .empty,
    /// `rels` by kind, external flag and target, so each link costs a lookup.
    rel_ids: std.StringHashMapUnmanaged([]const u8) = .empty,
    media: std.ArrayList(Media) = .empty,
    images: std.StringHashMapUnmanaged(usize) = .empty,
    /// Numbering instances: their abstract definition (0 bullets, 1 numbers) and start.
    nums: std.ArrayList(struct { abstract: u32, start: u32 }) = .empty,
    footnotes: std.ArrayList(u8) = .empty,
    notes_done: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    next_note: u32 = 1,
    /// Ids that are link targets → bookmark names.
    marks: std.StringHashMapUnmanaged([]const u8) = .empty,
    next_bookmark: u32 = 1,
    next_drawing: u32 = 1,
    /// Drawn diagrams (SVG) by node.
    diagrams: core.DiagramMap = .empty,

    pub fn init(a: Allocator, d: *const Doc, opts: Options) !Writer {
        var w: Writer = .{ .a = a, .doc = d, .out = .{ .a = a }, .opts = opts };
        w.diagrams = try core.renderDiagrams(&w.out, d, opts.diagrams);
        try w.collectIds();
        return w;
    }

    fn collectIds(w: *Writer) !void {
        const d = w.doc;
        for (d.nodes, 0..) |n, k| {
            const i: u32 = @intCast(k);
            if (d.info[i].id.len > 0) try w.addMark(d.info[i].id);
            const id = switch (n.kind) {
                .paragraph, .math_block => doc_mod.idOf(d.lineAttrs(i)),
                .heading => doc_mod.idOf(d.aux(i)),
                .div => doc_mod.idOf(d.divAttrs(i)),
                else => "",
            };
            if (id.len > 0) try w.addMark(id);
        }
        for (d.refs.items) |r| try w.addMark(try std.fmt.allocPrint(w.a, "ref-{s}", .{r.key}));
    }

    /// A bookmark name for an id: Word's rules (a letter first, letters,
    /// digits and `_`, at most 40 characters), kept readable and unique.
    fn addMark(w: *Writer, id: []const u8) !void {
        if (w.marks.contains(id)) return;
        var name: std.ArrayList(u8) = .empty;
        if (!std.ascii.isAlphabetic(id[0])) try name.append(w.a, 'x');
        for (id) |c| if (name.items.len < 32) try name.append(w.a, if (std.ascii.isAlphanumeric(c)) c else '_');
        try name.print(w.a, "_{d}", .{w.marks.count()});
        try w.marks.put(w.a, id, name.items);
    }

    pub fn markOf(w: *const Writer, id: []const u8) ?[]const u8 {
        return if (id.len == 0) null else w.marks.get(id);
    }

    // ============================================================ dispatch

    pub fn document(w: *Writer) !void {
        if (try Extension.dispatchDocument(w.opts.extensions, w)) return;
        try w.titleBlock();
        if (w.opts.toc) try w.contents();
        try w.body();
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

    /// Inline Markdown from a metadata string, as runs.
    pub fn fragment(w: *Writer, md: []const u8) !void {
        try core.fragment(w, md);
    }

    // ================================================================ emit

    pub fn raw(w: *Writer, s: []const u8) !void {
        try w.out.raw(s);
    }

    pub fn print(w: *Writer, comptime fmt_: []const u8, args: anytype) !void {
        try w.out.print(fmt_, args);
    }

    pub fn warn(w: *Writer, comptime fmt_: []const u8, args: anytype) !void {
        try w.out.warn(fmt_, args);
    }

    /// Text escaped for XML.
    pub fn esc(w: *Writer, s: []const u8) !void {
        for (s) |c| switch (c) {
            '&' => try w.raw("&amp;"),
            '<' => try w.raw("&lt;"),
            '>' => try w.raw("&gt;"),
            '"' => try w.raw("&quot;"),
            0...8, 11, 12, 14...31 => {},
            else => try w.out.byte(c),
        };
    }

    /// Open a paragraph (closing one left open); the next list number and
    /// the current indent apply.
    pub fn openP(w: *Writer, p: Para) !void {
        if (w.in_para) try w.closeP();
        w.in_para = true;
        w.last_table = false;
        try w.raw("<w:p><w:pPr>");
        var style = if (p.style.len > 0) p.style else w.body_style;
        if (w.after_heading and std.mem.eql(u8, style, "BodyText")) style = "FirstParagraph";
        w.after_heading = std.mem.startsWith(u8, style, "Heading") or std.mem.eql(u8, style, "AbstractTitle") or (w.after_heading and std.mem.eql(u8, style, "Eyebrow"));
        try w.print("<w:pStyle w:val=\"{s}\"/>", .{style});
        w.head_para = false;
        for (head_styles) |h| w.head_para = w.head_para or std.mem.startsWith(u8, style, h);
        if (p.keep_next) try w.raw("<w:keepNext/>");
        if (p.keep_lines) try w.raw("<w:keepLines/>");
        if (p.page_break) try w.raw("<w:pageBreakBefore/>");
        const num = p.num orelse w.pending_num;
        w.pending_num = null;
        if (num) |n| try w.print("<w:numPr><w:ilvl w:val=\"{d}\"/><w:numId w:val=\"{d}\"/></w:numPr>", .{ n.level, n.id });
        try w.raw(p.border);
        try w.raw(p.shading);
        try w.raw(p.tabs);
        try w.raw(p.spacing);
        const ind = w.indent + p.indent;
        if (ind > 0 and num == null) try w.print("<w:ind w:left=\"{d}\"/>", .{ind});
        if (p.jc.len > 0) try w.print("<w:jc w:val=\"{s}\"/>", .{p.jc});
        try w.raw("</w:pPr>");
        w.para_bookmark = null;
        if (w.markOf(p.id)) |m| {
            const bid = w.next_bookmark;
            w.next_bookmark += 1;
            try w.print("<w:bookmarkStart w:id=\"{d}\" w:name=\"{s}\"/>", .{ bid, m });
            w.para_bookmark = bid;
        }
    }

    pub fn closeP(w: *Writer) !void {
        if (!w.in_para) return;
        if (w.para_bookmark) |bid| try w.print("<w:bookmarkEnd w:id=\"{d}\"/>", .{bid});
        w.para_bookmark = null;
        try w.raw("</w:p>\n");
        w.in_para = false;
    }

    /// A paragraph of plain text in a style.
    pub fn simpleP(w: *Writer, style: []const u8, s: []const u8) !void {
        try w.openP(.{ .style = style });
        try w.text(s);
        try w.closeP();
    }

    fn rPr(w: *Writer, f: Fmt) !void {
        const any = f.style.len > 0 or f.bold or f.italic or f.caps or f.strike or f.color.len > 0 or f.size > 0 or f.shading.len > 0 or f.vert != .baseline or f.mono or f.head;
        if (!any) return;
        const t = w.opts.theme;
        try w.raw("<w:rPr>");
        if (f.style.len > 0) try w.print("<w:rStyle w:val=\"{s}\"/>", .{f.style});
        // a weight or slant that is a family of its own replaces Word's bold or italic
        const head = f.head or w.head_para;
        const strong_face = if (head) t.head_strong_font else t.strong_font;
        var font: []const u8 = "";
        var bold = f.bold;
        var italic = f.italic;
        if (f.mono) {
            font = t.mono_font;
        } else if (!head and f.bold and f.italic and t.strong_italic_font.len > 0) {
            font = t.strong_italic_font;
            bold = false;
            italic = false;
        } else if (f.bold and strong_face.len > 0) {
            font = strong_face;
            bold = false;
        } else if (!head and f.italic and t.italic_font.len > 0) {
            font = t.italic_font;
            italic = false;
        } else if (f.head) font = t.head_font;
        if (font.len > 0) try w.print("<w:rFonts w:ascii=\"{0s}\" w:hAnsi=\"{0s}\" w:cs=\"{0s}\"/>", .{font});
        if (bold) try w.raw("<w:b/><w:bCs/>");
        if (italic) try w.raw("<w:i/><w:iCs/>");
        if (f.caps) try w.raw("<w:caps/>");
        if (f.strike) try w.raw("<w:strike/>");
        if (f.color.len > 0) try w.print("<w:color w:val=\"{s}\"/>", .{f.color});
        if (f.size > 0) try w.print("<w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ f.size, f.size });
        if (f.shading.len > 0) try w.print("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{s}\"/>", .{f.shading});
        if (f.vert != .baseline) try w.print("<w:vertAlign w:val=\"{s}\"/>", .{@tagName(f.vert)});
        try w.raw("</w:rPr>");
    }

    /// A run of text in the current formatting (opens a paragraph if none is).
    pub fn text(w: *Writer, s: []const u8) !void {
        if (s.len == 0) return;
        if (!w.in_para) try w.openP(.{});
        try w.raw("<w:r>");
        try w.rPr(w.fmt);
        try w.raw("<w:t xml:space=\"preserve\">");
        try w.esc(s);
        try w.raw("</w:t></w:r>");
    }

    /// A run of text with formatting added to the current.
    pub fn textWith(w: *Writer, f: Fmt, s: []const u8) !void {
        const saved = w.fmt;
        defer w.fmt = saved;
        w.fmt = merge(saved, f);
        try w.text(s);
    }

    fn merge(base: Fmt, f: Fmt) Fmt {
        var m = base;
        if (f.style.len > 0) m.style = f.style;
        m.bold = m.bold or f.bold;
        m.italic = m.italic or f.italic;
        m.caps = m.caps or f.caps;
        m.strike = m.strike or f.strike;
        if (f.color.len > 0) m.color = f.color;
        if (f.size > 0) m.size = f.size;
        if (f.shading.len > 0) m.shading = f.shading;
        if (f.vert != .baseline) m.vert = f.vert;
        m.mono = m.mono or f.mono;
        m.head = m.head or f.head;
        return m;
    }

    /// Inline children with formatting added.
    pub fn inlinesWith(w: *Writer, f: Fmt, i: u32) !void {
        const saved = w.fmt;
        defer w.fmt = saved;
        w.fmt = merge(saved, f);
        try w.inlines(i);
    }

    pub fn lineBreak(w: *Writer) !void {
        if (!w.in_para) try w.openP(.{});
        try w.raw("<w:r><w:br/></w:r>");
    }

    pub fn tab(w: *Writer) !void {
        try w.raw("<w:r>");
        try w.rPr(w.fmt);
        try w.raw("<w:tab/></w:r>");
    }

    // ============================================================= inlines

    pub fn defaultInline(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        const src = w.doc.src;
        switch (n.kind) {
            .text => try w.text(n.content(src)),
            .soft_break => try w.text(" "),
            .hard_break => try w.lineBreak(),
            .emph => try w.inlinesWith(.{ .italic = true }, i),
            .strong => try w.inlinesWith(.{ .bold = true }, i),
            .strikethrough => try w.inlinesWith(.{ .strike = true }, i),
            .code_span => try w.textWith(.{ .style = "VerbatimChar" }, try w.pieces(i, " ")),
            .math_span => try w.math(i, false),
            .link => try w.link(n.aux(src), i, null),
            .image => try w.image(i, true),
            .autolink => {
                var url: std.ArrayList(u8) = .empty;
                if ((n.flags & node.autolink_email) != 0) try url.appendSlice(w.a, "mailto:");
                if ((n.flags & node.autolink_www) != 0) try url.appendSlice(w.a, "http://");
                try url.appendSlice(w.a, n.aux(src));
                try w.link(url.items, null, n.content(src));
            },
            .wikilink => try w.text(n.content(src)),
            .footnote_ref => try w.footnoteRef(i),
            .entity => try w.entity(n.content(src)),
            .html_inline => if (isBr(n.content(src))) try w.lineBreak(),
            .span => try w.inlines(i),
            .xref => try w.xref(i),
            else => {},
        }
    }

    pub fn pieces(w: *Writer, i: u32, sep: []const u8) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) {
            if (buf.items.len > 0) try buf.appendSlice(w.a, sep);
            try buf.appendSlice(w.a, w.doc.content(x));
        }
        return buf.items;
    }

    fn isBr(tag: []const u8) bool {
        const t = std.mem.trim(u8, tag, " ");
        if (t.len < 4 or !std.ascii.startsWithIgnoreCase(t, "<br")) return false;
        return std.mem.eql(u8, std.mem.trim(u8, t[3..], " /"), ">");
    }

    fn entity(w: *Writer, ref: []const u8) !void {
        const entities = @import("../syntax/entities.zig");
        var buf: [8]u8 = undefined;
        if (ref.len > 2 and ref[1] == '#') {
            const hex = ref[2] == 'x' or ref[2] == 'X';
            const digits = ref[(if (hex) @as(usize, 3) else 2) .. ref.len - 1];
            const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch 0xFFFD;
            const len = std.unicode.utf8Encode(if (cp == 0) 0xFFFD else cp, &buf) catch return w.text(ref);
            return w.text(buf[0..len]);
        }
        if (entities.lookup(ref[1 .. ref.len - 1])) |cps| {
            for (cps) |cp| if (cp != 0) {
                const len = std.unicode.utf8Encode(cp, &buf) catch continue;
                try w.text(buf[0..len]);
            };
            return;
        }
        try w.text(ref);
    }

    /// A hyperlink: to a bookmark (`#id`) or a URL; its text is node `i`'s
    /// inlines, else `label`.
    pub fn link(w: *Writer, dest_: []const u8, i: ?u32, label: ?[]const u8) !void {
        if (!w.in_para) try w.openP(.{});
        const dest = try core.unescapeDest(w.a, dest_);
        if (dest.len > 0 and dest[0] == '#') {
            const m = w.markOf(dest[1..]) orelse return w.linkText(i, label, false);
            try w.print("<w:hyperlink w:anchor=\"{s}\">", .{m});
        } else if (std.mem.indexOf(u8, dest, ":") != null) {
            const rid = try w.addRel("http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink", dest, true);
            try w.print("<w:hyperlink r:id=\"{s}\">", .{rid});
        } else return w.linkText(i, label, false); // a relative path: no meaning in a document
        try w.linkText(i, label, true);
        try w.raw("</w:hyperlink>");
    }

    fn linkText(w: *Writer, i: ?u32, label: ?[]const u8, styled: bool) !void {
        const saved = w.fmt;
        defer w.fmt = saved;
        if (styled) w.fmt = merge(saved, .{ .style = "Hyperlink" });
        if (i) |x| try w.inlines(x) else try w.text(label orelse "");
    }

    /// A Word footnote the first time; a later reference repeats its number.
    pub fn footnoteRef(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        if (inf.num.len == 0) return w.text(w.doc.nodes[i].outer(w.doc.src));
        const num = std.fmt.parseInt(u32, inf.num, 10) catch return;
        if (!w.in_para) try w.openP(.{});
        if (w.notes_done.get(num)) |id| {
            return w.textWith(.{ .vert = .superscript }, try std.fmt.allocPrint(w.a, "{d}", .{id}));
        }
        const id = w.next_note;
        w.next_note += 1;
        try w.notes_done.put(w.a, num, id);
        try w.print("<w:r><w:rPr><w:rStyle w:val=\"FootnoteReference\"/></w:rPr><w:footnoteReference w:id=\"{d}\"/></w:r>", .{id});
        // the note's text, written into the footnotes part
        const note = w.doc.notes.items[num - 1];
        const st = w.save();
        try w.print("<w:footnote w:id=\"{d}\">", .{id});
        w.body_style = "FootnoteText";
        try w.openP(.{});
        try w.raw("<w:r><w:rPr><w:rStyle w:val=\"FootnoteReference\"/></w:rPr><w:footnoteRef/></w:r><w:r><w:t xml:space=\"preserve\"> </w:t></w:r>");
        if (note.def != none) {
            var first = true;
            var c = w.doc.child(note.def);
            while (c) |x| : (c = w.doc.next(x)) {
                if (first and w.doc.nodes[x].kind == .paragraph) try w.inlines(x) else try w.block(x);
                first = false;
            }
        }
        try w.closeP();
        try w.raw("</w:footnote>\n");
        try w.footnotes.appendSlice(w.a, w.out.buf.items[st.at..]);
        w.restore(st);
    }

    /// Where the writer was: a component writes elsewhere (a footnote) and comes back.
    pub const State = struct { at: usize, in_para: bool, fmt: Fmt, body_style: []const u8, indent: u32, bookmark: ?u32, num: ?Num };

    pub fn save(w: *Writer) State {
        const s: State = .{ .at = w.out.buf.items.len, .in_para = w.in_para, .fmt = w.fmt, .body_style = w.body_style, .indent = w.indent, .bookmark = w.para_bookmark, .num = w.pending_num };
        w.in_para = false;
        w.fmt = .{};
        w.indent = 0;
        w.pending_num = null;
        return s;
    }

    pub fn restore(w: *Writer, s: State) void {
        w.out.buf.shrinkRetainingCapacity(s.at);
        w.in_para = s.in_para;
        w.fmt = s.fmt;
        w.body_style = s.body_style;
        w.indent = s.indent;
        w.para_bookmark = s.bookmark;
        w.pending_num = s.num;
    }

    /// A citation (`[1]` linked to its reference) or a cross-reference
    /// (`Section 01` linked to its target).
    pub fn xref(w: *Writer, i: u32) !void {
        if (w.doc.citesOf(i)) |cites| {
            const numeric = w.doc.cite_style == .numeric;
            try w.text(if (numeric) "[" else "(");
            for (cites, 0..) |c, k| {
                if (k > 0) try w.text(if (numeric) ", " else "; ");
                try w.link(try std.fmt.allocPrint(w.a, "#ref-{s}", .{c.key}), null, c.text);
            }
            return w.text(if (numeric) "]" else ")");
        }
        const id = w.doc.aux(i);
        const label = w.doc.labels.get(id) orelse {
            if (!w.doc.frag) try w.warn("unresolved cross-reference [@{s}]", .{id});
            return w.text(id);
        };
        // "Section 01": the number kept with its word
        const nb = try std.mem.replaceOwned(u8, w.a, label, " ", "\u{a0}");
        try w.link(try std.fmt.allocPrint(w.a, "#{s}", .{id}), null, nb);
    }

    /// Office Math: inline in the paragraph, or a display paragraph's own.
    pub fn math(w: *Writer, i: u32, display: bool) !void {
        const tex = std.mem.trim(u8, try w.doc.mathTex(i), " \n");
        if (!w.in_para) try w.openP(.{});
        try w.raw(try texmath.toOmml(w.a, tex, display));
    }

    // ============================================================== blocks

    pub fn defaultBlock(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        switch (n.kind) {
            .paragraph => {
                if (w.doc.isImplicitFigure(i)) return w.implicitFigure(i);
                const id = blk: {
                    const a1 = doc_mod.idOf(w.doc.lineAttrs(i));
                    break :blk if (a1.len > 0) a1 else doc_mod.idOf(w.doc.aux(i));
                };
                try w.openP(.{ .id = id });
                try w.inlines(i);
                try w.closeP();
            },
            .heading => try w.heading(i),
            .block_quote => {
                if (n.flags == 0) {
                    const saved = w.body_style;
                    defer w.body_style = saved;
                    w.body_style = "BlockText";
                    return w.blocks(i);
                }
                const kind = @tagName(@as(node.Callout, @fromBackingInt(@intCast(n.flags))));
                try w.openBox(.{ .fill = w.opts.theme.fill, .left = 18, .left_color = w.opts.theme.accent });
                try w.openP(.{ .style = "BoxLabel" });
                if (n.aux_len > 0) try w.text(w.doc.aux(i)) else {
                    try w.text(&.{std.ascii.toUpper(kind[0])});
                    try w.text(kind[1..]);
                }
                try w.closeP();
                try w.blocks(i);
                try w.closeBox();
            },
            .list => try w.list(i),
            .code_block => try w.codeBlock(i),
            .math_block => {
                const inf = w.doc.info[i];
                try w.openP(.{ .style = "DisplayMath", .id = if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.lineAttrs(i)) });
                try w.math(i, true);
                if (inf.num.len > 0) {
                    try w.tab();
                    try w.text(try std.fmt.allocPrint(w.a, "({s})", .{inf.num}));
                }
                try w.closeP();
                if (inf.caption != none) {
                    try w.openP(.{ .style = "Caption" });
                    try w.inlines(inf.caption);
                    try w.closeP();
                }
            },
            .thematic_break => {
                try w.openP(.{ .style = "Rule" });
                try w.closeP();
            },
            .html_block => {
                if (std.mem.trim(u8, try w.codeText(i), " \n").len > 0) try w.warn("a raw HTML block was left out of the DOCX", .{});
            },
            .table => try w.table(i),
            .caption => {
                if (w.doc.info[i].role != .none) return;
                try w.openP(.{ .style = "Caption" });
                try w.inlines(i);
                try w.closeP();
            },
            .def_list => try w.defList(i),
            .div => try w.div(i),
            else => {}, // footnote definitions (written where referenced), frontmatter, link defs
        }
    }

    /// `Heading N` with the resolved number as a prefix, and a bookmark.
    pub fn heading(w: *Writer, i: u32) !void {
        const level = w.doc.nodes[i].flags & 7;
        const inf = w.doc.info[i];
        const style = try std.fmt.allocPrint(w.a, "Heading{d}", .{level});
        try w.openP(.{ .style = style, .id = if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.aux(i)) });
        if (inf.num.len > 0 and !std.mem.eql(u8, inf.num, "—")) {
            try w.textWith(.{ .style = "SecNo" }, inf.num);
            try w.text("  ");
        }
        try w.inlines(i);
        try w.closeP();
    }

    pub fn list(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const ordered = (n.flags & node.list_ordered) != 0;
        const tight = (n.flags & node.list_tight) != 0;
        try w.nums.append(w.a, .{ .abstract = if (ordered) 1 else 0, .start = if (ordered) n.aux_off else 1 });
        const num_id: u32 = @intCast(w.nums.items.len);
        const level = w.list_depth;
        w.list_depth += 1;
        defer w.list_depth -= 1;
        const saved_style = w.body_style;
        const saved_indent = w.indent;
        defer {
            w.body_style = saved_style;
            w.indent = saved_indent;
        }
        w.body_style = if (w.list_style.len > 0) w.list_style else if (tight) "Compact" else "ListBody";
        var c = w.doc.child(i);
        while (c) |item| : (c = w.doc.next(item)) {
            const f = w.doc.nodes[item].flags;
            w.indent = saved_indent;
            w.pending_num = .{ .id = num_id, .level = @min(level, 8) };
            // the item's later paragraphs align with its text
            const first = w.doc.child(item);
            if ((f & node.item_task) != 0) {
                try w.openP(.{});
                try w.text(if ((f & node.item_checked) != 0) "\u{2612} " else "\u{2610} ");
                if (first) |x| if (w.doc.nodes[x].kind == .paragraph) try w.inlines(x);
                try w.closeP();
                var rest = if (first) |x| w.doc.next(x) else null;
                w.indent = 360 * (level + 1);
                while (rest) |x| : (rest = w.doc.next(x)) try w.block(x);
                continue;
            }
            var b = first;
            var k: usize = 0;
            while (b) |x| : (b = w.doc.next(x)) {
                if (k == 1) w.indent = 360 * (level + 1);
                try w.block(x);
                k += 1;
            }
            if (k == 0) {
                try w.openP(.{});
                try w.closeP();
            }
        }
        w.pending_num = null;
    }

    pub fn codeText(w: *Writer, i: u32) ![]const u8 {
        return w.doc.codeTextAlloc(w.a, i);
    }

    /// One `Source Code` paragraph, its lines parted by breaks; a raw SVG
    /// block is a picture; other raw formats are left out.
    pub fn codeBlock(w: *Writer, i: u32) !void {
        const info = std.mem.trim(u8, w.doc.aux(i), " \t");
        const code = try w.codeText(i);
        if (rawFormat(info)) |fmt_| {
            if (std.mem.eql(u8, fmt_, "svg") or std.mem.eql(u8, fmt_, "openxml")) {
                if (fmt_[0] == 'o') return w.raw(code);
                try w.openP(.{ .style = "Figure" });
                try w.picture(try core.svgStyle(w.a, try core.svgFix(w.a, std.mem.trim(u8, code, " \n")), w.opts.svg_css), "svg", "", null);
                return w.closeP();
            }
            if (std.mem.trim(u8, code, " \n").len > 0) try w.warn("a raw {s} block was left out of the DOCX", .{fmt_});
            return;
        }
        if (w.diagrams.get(i)) |drawn| {
            // a drawn diagram: a picture at its own width up to the line's (the SVG, and
            // the PNG for readers without SVG), then its caption
            const pic = try core.svgStyle(w.a, try core.svgFix(w.a, std.mem.trim(u8, drawn.svg, " \n")), w.opts.svg_css);
            const width = if (imageSize(pic, "svg")) |sz| sz[0] else null;
            try w.openP(.{ .style = "Figure", .keep_next = w.doc.info[i].caption != none, .id = if (w.doc.info[i].caption == none) w.doc.info[i].id else "" });
            try w.pictureWithFallback(pic, "svg", drawn.png, "", width);
            try w.closeP();
            return w.figureCaption(i);
        }
        try w.openP(.{ .style = "SourceCode" });
        const src = std.mem.trimEnd(u8, code, "\n");
        const toks = if (w.opts.code_colors != null) try highlight.tokens(w.a, w.doc.codeLang(i), src) else null;
        const ps = if (toks) |ts| try highlight.pieces(w.a, src, ts) else &[_]highlight.Piece{.{ .kind = null, .text = src }};
        for (ps) |p| {
            // a piece may span lines: each a run, a break between
            const f: Fmt = if (p.kind) |k| .{ .color = w.opts.code_colors.?[@backingInt(k)], .italic = k == .comment } else .{};
            var lines = std.mem.splitScalar(u8, p.text, '\n');
            var first = true;
            while (lines.next()) |line| {
                if (!first) try w.lineBreak();
                first = false;
                try w.textWith(f, line);
            }
        }
        try w.closeP();
    }

    pub fn defList(w: *Writer, i: u32) !void {
        var c = w.doc.child(i);
        const saved = w.indent;
        defer w.indent = saved;
        while (c) |x| : (c = w.doc.next(x)) {
            if (w.doc.nodes[x].kind == .def_term) {
                w.indent = saved;
                try w.openP(.{ .style = "DefTerm" });
                try w.inlines(x);
                try w.closeP();
            } else {
                w.indent = saved + 360;
                try w.blocks(x);
            }
        }
    }

    // ================================================================ divs

    pub fn div(w: *Writer, i: u32) anyerror!void {
        const name = w.doc.divName(i);
        const inf = w.doc.info[i];
        if (std.mem.eql(u8, name, "figure")) {
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (x != inf.caption) {
                const saved = w.body_style;
                w.body_style = "Figure";
                try w.block(x);
                w.body_style = saved;
            };
            return w.figureCaption(i);
        }
        if (std.mem.eql(u8, name, "abstract")) {
            try w.simpleP("AbstractTitle", "Abstract");
            const saved = w.body_style;
            defer w.body_style = saved;
            w.body_style = "Abstract";
            return w.blocks(i);
        }
        if (std.mem.eql(u8, name, "references")) return w.references();
        if (std.mem.eql(u8, name, "widget")) return w.widgetFallback(i);
        try w.blocks(i);
    }

    /// A widget's fallback blocks (its code, style and data are the web's).
    pub fn widgetFallback(w: *Writer, i: u32) !void {
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) if (!widgets.isPart(w.doc, x)) try w.block(x);
    }

    /// `Figure 3. …` under a figure.
    pub fn figureCaption(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        if (inf.caption == none) return;
        try w.openP(.{ .style = "Caption", .id = inf.id });
        if (inf.num.len > 0) try w.textWith(.{ .bold = true, .head = true }, try std.fmt.allocPrint(w.a, "Figure {s}. ", .{inf.num}));
        try w.inlines(inf.caption);
        try w.closeP();
    }

    pub fn implicitFigure(w: *Writer, i: u32) !void {
        try w.openP(.{ .style = "Figure", .keep_next = true });
        try w.image(w.doc.loneImage(i).?, false);
        try w.closeP();
        try w.figureCaption(i);
    }

    /// A framed block: a one-cell table filling the line. Write blocks into it, then `closeBox`.
    pub fn openBox(w: *Writer, b: Box) !void {
        try w.closeP();
        try w.spaceBefore();
        try w.raw("<w:tbl><w:tblPr><w:tblW w:w=\"5000\" w:type=\"pct\"/><w:tblBorders>");
        const sides = [_]struct { []const u8, u32 }{ .{ "top", b.top }, .{ "left", b.left }, .{ "bottom", b.bottom }, .{ "right", b.right } };
        for (sides) |s| {
            if (s[1] == 0) {
                try w.print("<w:{s} w:val=\"nil\"/>", .{s[0]});
            } else {
                const color = if (std.mem.eql(u8, s[0], "left") and b.left_color.len > 0) b.left_color else b.color;
                try w.print("<w:{s} w:val=\"single\" w:sz=\"{d}\" w:space=\"0\" w:color=\"{s}\"/>", .{ s[0], s[1], color });
            }
        }
        try w.raw("<w:insideH w:val=\"nil\"/><w:insideV w:val=\"nil\"/></w:tblBorders>");
        try w.print("<w:tblLayout w:type=\"fixed\"/><w:tblCellMar><w:top w:w=\"{0d}\" w:type=\"dxa\"/><w:left w:w=\"{1d}\" w:type=\"dxa\"/><w:bottom w:w=\"{0d}\" w:type=\"dxa\"/><w:right w:w=\"{1d}\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr>", .{ b.pad_y, b.pad });
        try w.print("<w:tblGrid><w:gridCol w:w=\"{d}\"/></w:tblGrid><w:tr><w:trPr><w:cantSplit/></w:trPr><w:tc><w:tcPr><w:tcW w:w=\"5000\" w:type=\"pct\"/>", .{w.textWidth()});
        if (b.fill.len > 0) try w.print("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{s}\"/>", .{b.fill});
        try w.raw("</w:tcPr>");
        w.last_table = false;
    }

    pub fn closeBox(w: *Writer) !void {
        try w.closeP();
        try w.endCell();
        try w.raw("</w:tc></w:tr></w:tbl>\n");
        try w.gap();
    }

    /// A cell must end with a paragraph.
    pub fn endCell(w: *Writer) !void {
        try w.closeP();
        const b = w.out.buf.items;
        if (w.last_table or std.mem.endsWith(u8, b, "<w:tc>") or std.mem.endsWith(u8, b, "</w:tcPr>")) {
            try w.raw("<w:p><w:pPr><w:pStyle w:val=\"Compact\"/></w:pPr></w:p>");
        }
        w.last_table = false;
    }

    /// A small gap before a table or framed block (a table has no space
    /// before of its own), unless one is already there.
    pub fn spaceBefore(w: *Writer) !void {
        try w.closeP();
        const b = w.out.buf.items;
        if (std.mem.endsWith(u8, b, "<w:pStyle w:val=\"Gap\"/></w:pPr></w:p>\n") or std.mem.endsWith(u8, b, "<w:tc>") or std.mem.endsWith(u8, b, "</w:tcPr>") or b.len == 0) return;
        try w.raw("<w:p><w:pPr><w:pStyle w:val=\"Gap\"/></w:pPr></w:p>\n");
    }

    /// A small empty paragraph after a table, so two tables don't merge.
    pub fn gap(w: *Writer) !void {
        try w.raw("<w:p><w:pPr><w:pStyle w:val=\"Gap\"/></w:pPr></w:p>\n");
        w.last_table = true;
    }

    // ============================================================== tables

    pub fn textWidth(w: *const Writer) u32 {
        const page_w: u32 = if (w.opts.paper == .a4) 11906 else 12240;
        return page_w - 2 * w.opts.margin - w.indent;
    }

    /// Column widths (twips) by content: every column at least as wide as
    /// its longest word (so nothing breaks inside a word), the rest of the
    /// line shared out by how much text each column has (damped, since long
    /// cells wrap).
    pub fn columnWidths(w: *Writer, g: Doc.Grid, ncols: usize) ![]u32 {
        const min = try w.a.alloc(f64, ncols);
        const want = try w.a.alloc(f64, ncols);
        @memset(min, 3);
        @memset(want, 3);
        for (g.rows) |cells| for (cells, 0..) |cell, ci| {
            if (cell.hidden or ci >= ncols) continue;
            const t = try w.doc.plainText(cell.node);
            var words = std.mem.tokenizeAny(u8, t, " \n\t");
            var longest: f64 = 0;
            while (words.next()) |word| longest = @max(longest, @as(f64, @floatFromInt(std.unicode.utf8CountCodepoints(word) catch word.len)));
            const len: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(t) catch t.len);
            if (cell.colspan > 1) continue; // a spanning cell's width is its columns'
            min[ci] = @max(min[ci], @min(longest, 24) + 1.5);
            want[ci] = @max(want[ci], @min(len, 40) + @sqrt(@max(len - 40, 0)) * 3);
        };
        // characters → twips: the table's type is ~0.88 of the body's, a character ~0.5 em
        const per_char: f64 = w.opts.theme.size * 0.88 * 0.52 * 20;
        const tw: f64 = @floatFromInt(w.textWidth());
        var min_total: f64 = 0;
        var extra_total: f64 = 0;
        for (min, want) |m, x| {
            min_total += m * per_char;
            extra_total += @max(x - m, 0);
        }
        const out = try w.a.alloc(u32, ncols);
        if (min_total >= tw) {
            // too many long words for the line: a column keeps up to 12
            // characters (a short label stays whole), the long ones share the rest
            var floor_total: f64 = 0;
            var over_total: f64 = 0;
            for (min) |m| {
                floor_total += @min(m, 12) * per_char;
                over_total += @max(m - 12, 0);
            }
            const rest = @max(tw - floor_total, 0);
            for (min, 0..) |m, k| {
                const over = if (over_total > 0) rest * @max(m - 12, 0) / over_total else 0;
                out[k] = @intFromFloat(@min(m, 12) * per_char * @min(1, tw / floor_total) + over);
            }
            return out;
        }
        const spare = tw - min_total;
        for (min, want, 0..) |m, x, k| {
            const share = if (extra_total > 0) spare * @max(x - m, 0) / extra_total else spare / @as(f64, @floatFromInt(ncols));
            out[k] = @intFromFloat(m * per_char + share);
        }
        return out;
    }

    pub fn table(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        const g = try w.doc.grid(i);
        if (g.rows.len == 0) return;
        const ncols = g.rows[0].len;
        if (inf.caption != none) {
            try w.openP(.{ .style = "TableCaption", .keep_next = true, .id = inf.id });
            if (inf.num.len > 0) try w.textWith(.{ .bold = true, .head = true }, try std.fmt.allocPrint(w.a, "Table {s}. ", .{inf.num}));
            try w.inlines(inf.caption);
            try w.closeP();
        }
        if (inf.caption == none) try w.spaceBefore() else try w.closeP();
        const widths = try w.columnWidths(g, ncols);
        try w.raw("<w:tbl><w:tblPr><w:tblStyle w:val=\"Table\"/><w:tblW w:w=\"5000\" w:type=\"pct\"/><w:tblLayout w:type=\"fixed\"/><w:tblLook w:val=\"04A0\" w:firstRow=\"1\" w:lastRow=\"0\" w:firstColumn=\"0\" w:lastColumn=\"0\" w:noHBand=\"1\" w:noVBand=\"1\"/></w:tblPr><w:tblGrid>");
        for (widths) |x| try w.print("<w:gridCol w:w=\"{d}\"/>", .{x});
        try w.raw("</w:tblGrid>\n");
        // cells covered by a rowspan from above: Word's vertical merge
        const cont = try w.a.alloc(bool, g.rows.len * ncols);
        @memset(cont, false);
        for (g.rows, 0..) |cells, ri| for (cells, 0..) |cell, ci| {
            if (cell.hidden or cell.rowspan <= 1) continue;
            var r = ri + 1;
            while (r < ri + cell.rowspan and r < g.rows.len) : (r += 1) cont[r * ncols + ci] = true;
        };
        const col_class = try w.columnClasses(i, ncols);
        const saved_style = w.body_style;
        const saved_indent = w.indent;
        defer {
            w.body_style = saved_style;
            w.indent = saved_indent;
        }
        w.indent = 0;
        for (g.rows, 0..) |cells, ri| {
            const header = ri == 0;
            try w.raw("<w:tr><w:trPr><w:cantSplit/>");
            if (header) try w.raw("<w:tblHeader/>");
            try w.raw("</w:trPr>");
            var ci: usize = 0;
            while (ci < ncols) : (ci += 1) {
                const cell = cells[ci];
                const merged_below = cont[ri * ncols + ci];
                if (cell.hidden and !merged_below) continue; // covered by a colspan
                // a vertically merged cell: the span of the cell that opened it
                var span: u32 = cell.colspan;
                if (merged_below) {
                    var r = ri;
                    while (r > 0 and cont[r * ncols + ci]) r -= 1;
                    span = g.rows[r][ci].colspan;
                }
                var cw: u32 = 0;
                for (0..span) |k| cw += if (ci + k < ncols) widths[ci + k] else 0;
                try w.print("<w:tc><w:tcPr><w:tcW w:w=\"{d}\" w:type=\"dxa\"/>", .{cw});
                if (span > 1) try w.print("<w:gridSpan w:val=\"{d}\"/>", .{span});
                if (merged_below) try w.raw("<w:vMerge/>") else if (cell.rowspan > 1) try w.raw("<w:vMerge w:val=\"restart\"/>");
                if (!cell.hidden) if (w.cellFill(cell.node)) |fill| try w.print("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{s}\"/>", .{fill});
                try w.raw("</w:tcPr>");
                if (!merged_below) {
                    w.body_style = if (header) "TableHeader" else "TableText";
                    const jc: []const u8 = switch (@as(node.Align, @fromBackingInt(@intCast(w.doc.nodes[cell.node].flags)))) {
                        .center => "center",
                        .right => "right",
                        else => if (!header and isNumeric(col_class[ci])) "right" else "",
                    };
                    try w.openP(.{ .jc = jc });
                    try w.cellContent(cell.node, cells, ci);
                }
                try w.endCell();
                try w.raw("</w:tc>");
                if (span > 1) ci += span - 1;
            }
            try w.raw("</w:tr>\n");
        }
        try w.raw("</w:tbl>\n");
        try w.gap();
    }

    /// A cell's inlines; an extension may override to shade or style it
    /// (the cell node, its row and column are given).
    pub fn cellContent(w: *Writer, cell: u32, _: []const Doc.Cell, _: usize) !void {
        try w.inlines(cell);
    }

    /// The theme's fill for a cell's classes, else its row's.
    fn cellFill(w: *Writer, cell: u32) ?[]const u8 {
        const row = w.doc.nodes[cell].parent;
        for ([_][]const u8{ w.doc.aux(cell), if (row != none) w.doc.aux(row) else "" }) |t| {
            for (w.opts.theme.cell_fills) |cf| if (attrs.Iterator.has(t, .class, cf[0])) return cf[1];
        }
        return null;
    }

    fn isNumeric(cls: []const u8) bool {
        return std.mem.eql(u8, cls, "num") or std.mem.eql(u8, cls, "n");
    }

    fn columnClasses(w: *Writer, i: u32, ncols: usize) ![]const []const u8 {
        const spec = attrs.Iterator.get(w.doc.blockAttrs(i), "cols") orelse "";
        const cls = try w.a.alloc([]const u8, ncols);
        @memset(cls, "");
        var it = std.mem.tokenizeScalar(u8, spec, ' ');
        var k: usize = 0;
        while (it.next()) |tok| : (k += 1) if (k < ncols and !std.mem.eql(u8, tok, ".")) {
            cls[k] = tok;
        };
        return cls;
    }

    // ============================================================== images

    /// An image, read through `Options.files` and sized to the line (its
    /// `{width=…}` in pixels, else its own size, at most the line); a
    /// missing one is its alt text in brackets and a warning.
    pub fn image(w: *Writer, i: u32, inline_image: bool) !void {
        const dest = try core.unescapeDest(w.a, w.doc.aux(i));
        const alt = try w.doc.plainText(i);
        const ext = extOf(dest);
        const ok_format = std.ascii.eqlIgnoreCase(ext, "png") or std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg") or std.ascii.eqlIgnoreCase(ext, "gif") or std.ascii.eqlIgnoreCase(ext, "svg");
        const remote = std.mem.indexOf(u8, dest, "://") != null;
        const data: ?[]const u8 = if (remote or !ok_format) null else if (w.opts.files) |f| try f.read(f.ctx, dest) else null;
        if (data == null) {
            try w.warn("image {s}: {s}; its description in its place", .{ dest, if (remote) "remote" else if (!ok_format) "a format Word doesn't take" else "not found" });
            return w.textWith(.{ .italic = true, .color = w.opts.theme.muted }, try std.fmt.allocPrint(w.a, "[{s}]", .{if (alt.len > 0) alt else dest}));
        }
        var width_px: ?f64 = null;
        if (attrs.Iterator.get(w.doc.imageAttrs(i), "width")) |px| width_px = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, px, "px")) catch null;
        const lower = try std.ascii.allocLowerString(w.a, ext);
        const bytes = if (std.mem.eql(u8, lower, "svg")) try core.svgFix(w.a, data.?) else data.?;
        _ = inline_image;
        try w.picture(bytes, if (std.mem.eql(u8, lower, "jpeg")) "jpg" else lower, alt, width_px);
    }

    /// An inline picture of `data` (`ext`: png, jpg, gif, svg).
    pub fn picture(w: *Writer, data: []const u8, ext: []const u8, alt: []const u8, width_px: ?f64) !void {
        return w.pictureWithFallback(data, ext, "", alt, width_px);
    }

    /// A picture whose SVG has a PNG beside it (`png`, if not empty): Word
    /// 2016 and later draw the SVG, everything else the PNG.
    pub fn pictureWithFallback(w: *Writer, data: []const u8, ext: []const u8, png: []const u8, alt: []const u8, width_px: ?f64) !void {
        if (!w.in_para) try w.openP(.{});
        const size = imageSize(data, ext) orelse [2]f64{ 600, 400 };
        // EMU: 9525 per pixel at 96 dpi; at most the line's width
        const max_emu: f64 = @floatFromInt(@as(u64, w.textWidth()) * 635);
        var cx = (width_px orelse size[0]) * 9525;
        if (ext[0] == 's' and width_px == null) cx = max_emu; // a diagram: the full measure
        if (cx > max_emu) cx = max_emu;
        const cy = cx * size[1] / size[0];
        const svg_rid = try w.addMedia(data, ext);
        const fallback = std.mem.eql(u8, ext, "svg") and png.len > 0;
        const rid = if (fallback) try w.addMedia(png, "png") else svg_rid;
        const id = w.next_drawing;
        w.next_drawing += 1;
        const cxi: u64 = @intFromFloat(cx);
        const cyi: u64 = @intFromFloat(cy);
        try w.print("<w:r><w:drawing><wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\"><wp:extent cx=\"{d}\" cy=\"{d}\"/><wp:docPr id=\"{d}\" name=\"Picture {d}\" descr=\"", .{ cxi, cyi, id, id });
        try w.esc(alt);
        try w.print("\"/><wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect=\"1\"/></wp:cNvGraphicFramePr><a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"><pic:pic><pic:nvPicPr><pic:cNvPr id=\"{d}\" name=\"image{d}.{s}\"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed=\"{s}\">", .{ id, id, ext, rid });
        if (std.mem.eql(u8, ext, "svg")) try w.print("<a:extLst><a:ext uri=\"{{96DAC541-7B7A-43D3-8B79-37D633B846F1}}\"><asvg:svgBlip xmlns:asvg=\"http://schemas.microsoft.com/office/drawing/2016/SVG/main\" r:embed=\"{s}\"/></a:ext></a:extLst>", .{svg_rid});
        try w.print("</a:blip><a:stretch><a:fillRect/></a:stretch></pic:blipFill><pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"{d}\" cy=\"{d}\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>", .{ cxi, cyi });
    }

    fn addMedia(w: *Writer, data: []const u8, ext: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(w.a, "media/image{d}.{s}", .{ w.media.items.len + 1, ext });
        const rid = try w.addRel("http://schemas.openxmlformats.org/officeDocument/2006/relationships/image", name, false);
        try w.media.append(w.a, .{ .name = name, .data = data, .rid = rid });
        return rid;
    }

    fn addRel(w: *Writer, kind: []const u8, target: []const u8, external: bool) ![]const u8 {
        const key = try std.fmt.allocPrint(w.a, "{s}\x00{c}\x00{s}", .{ kind, @as(u8, if (external) 'x' else 'i'), target });
        const slot = try w.rel_ids.getOrPut(w.a, key);
        if (slot.found_existing) return slot.value_ptr.*;
        const id = try std.fmt.allocPrint(w.a, "rId{d}", .{w.rels.items.len + 100});
        try w.rels.append(w.a, .{ .id = id, .kind = kind, .target = target, .external = external });
        slot.value_ptr.* = id;
        return id;
    }

    // ================================================================ frame

    /// Title, subtitle, authors and date.
    pub fn titleBlock(w: *Writer) !void {
        const d = w.doc;
        const title = std.mem.trim(u8, d.str("title"), " ");
        if (title.len == 0) return;
        try w.openP(.{ .style = "Title" });
        try w.fragment(title);
        try w.closeP();
        if (d.str("subtitle").len > 0) {
            try w.openP(.{ .style = "Subtitle" });
            try w.fragment(d.str("subtitle"));
            try w.closeP();
        }
        const authors = try core.strings(w.a, d.meta.get("author"));
        if (authors.len > 0) {
            try w.openP(.{ .style = "Author" });
            for (authors, 0..) |au, k| {
                if (k > 0) try w.text(", ");
                try w.fragment(au);
            }
            try w.closeP();
        }
        if (d.str("date").len > 0) try w.simpleP("Date", d.str("date"));
    }

    /// The contents: a TOC field whose entries (linked, without page
    /// numbers) are written in, so it reads before Word refreshes it.
    pub fn contents(w: *Writer) !void {
        const toc = w.doc.toc.items;
        if (toc.len < 2) return;
        try w.simpleP("TOCHeading", "Contents");
        for (toc, 0..) |e, k| {
            const level: u32 = switch (e.kind) {
                .part, .entry => 1,
                .sub => 2,
                .sub2 => 3,
            };
            try w.openP(.{ .style = try std.fmt.allocPrint(w.a, "TOC{d}", .{level}) });
            if (k == 0) try w.raw("<w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText xml:space=\"preserve\"> TOC \\o \"1-3\" \\h \\z \\u </w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"separate\"/></w:r>");
            const m = w.markOf(e.id);
            if (m) |name| try w.print("<w:hyperlink w:anchor=\"{s}\" w:history=\"1\">", .{name});
            if (e.num.len > 0 and !std.mem.eql(u8, e.num, "—")) {
                try w.textWith(.{ .style = "SecNo" }, e.num);
                try w.text("  ");
            }
            try w.fragment(e.text);
            if (m != null) try w.raw("</w:hyperlink>");
            if (k == toc.len - 1) try w.raw("<w:r><w:fldChar w:fldCharType=\"end\"/></w:r>");
            try w.closeP();
        }
    }

    /// The body, then the references (unless `::: references` placed them).
    pub fn body(w: *Writer) !void {
        try w.blocks(0);
        try w.closeP();
        var placed = false;
        for (w.doc.nodes, 0..) |n, i| placed = placed or (n.kind == .div and w.doc.isDiv(@intCast(i), "references"));
        if (!placed) try w.references();
    }

    pub fn references(w: *Writer) !void {
        if (w.doc.refs.items.len == 0) return;
        try w.simpleP("Heading2", "References");
        for (w.doc.refs.items) |r| {
            try w.openP(.{ .style = "Bibliography", .id = try std.fmt.allocPrint(w.a, "ref-{s}", .{r.key}) });
            if (w.doc.cite_style == .numeric) try w.text(try std.fmt.allocPrint(w.a, "[{d}] ", .{r.num}));
            if (r.authors.len > 0) try w.text(r.authors);
            if (r.year.len > 0) try w.text(try std.fmt.allocPrint(w.a, " ({s}). ", .{r.year})) else if (r.authors.len > 0) try w.text(". ");
            if (r.title.len > 0) {
                try w.textWith(.{ .italic = true }, std.mem.trimEnd(u8, r.title, "."));
                try w.text(". ");
            }
            for ([_][]const u8{ r.container, r.publisher, r.note }) |p| if (p.len > 0) {
                try w.text(std.mem.trimEnd(u8, p, "."));
                try w.text(". ");
            };
            if (r.url.len > 0) try w.link(r.url, null, r.url);
            try w.closeP();
        }
    }

    // ============================================================== package

    fn package(w: *Writer) ![]const u8 {
        const a = w.a;
        const t = w.opts.theme;
        var z: zip.Writer = .{ .a = a };

        // the document part
        var doc_xml: std.ArrayList(u8) = .empty;
        try doc_xml.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:document " ++ namespaces ++ "><w:body>\n");
        try doc_xml.appendSlice(a, w.out.buf.items);
        const page_w: u32 = if (w.opts.paper == .a4) 11906 else 12240;
        const page_h: u32 = if (w.opts.paper == .a4) 16838 else 15840;
        try doc_xml.appendSlice(a, "<w:sectPr>");
        if (w.opts.page_numbers) try doc_xml.appendSlice(a, "<w:footerReference w:type=\"default\" r:id=\"rIdFooter\"/>");
        try doc_xml.print(a, "<w:footnotePr><w:numFmt w:val=\"decimal\"/></w:footnotePr><w:pgSz w:w=\"{d}\" w:h=\"{d}\"/><w:pgMar w:top=\"{d}\" w:right=\"{d}\" w:bottom=\"{d}\" w:left=\"{d}\" w:header=\"708\" w:footer=\"600\" w:gutter=\"0\"/></w:sectPr>\n</w:body></w:document>\n", .{ page_w, page_h, w.opts.margin, w.opts.margin, w.opts.margin + 144, w.opts.margin });

        // fonts: embedded (obfuscated) in the font table
        var font_table: std.ArrayList(u8) = .empty;
        var font_rels: std.ArrayList(u8) = .empty;
        var font_files: std.ArrayList(struct { name: []const u8, data: []const u8 }) = .empty;
        try font_table.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:fonts xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">\n");
        try font_rels.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\n");
        for (w.opts.fonts, 0..) |f, fi| {
            const fam: []const u8 = switch (f.kind) {
                .serif => "roman",
                .sans => "swiss",
                .mono => "modern",
            };
            try font_table.print(a, "<w:font w:name=\"{s}\"><w:charset w:val=\"00\"/><w:family w:val=\"{s}\"/><w:pitch w:val=\"{s}\"/>", .{ f.family, fam, if (f.kind == .mono) "fixed" else "variable" });
            const cuts = [_]struct { []const u8, ?[]const u8 }{ .{ "embedRegular", f.regular }, .{ "embedBold", f.bold }, .{ "embedItalic", f.italic }, .{ "embedBoldItalic", f.bold_italic } };
            for (cuts, 0..) |c, ci| if (c[1]) |data| {
                const guid = try fontGuid(a, f.family, ci);
                const name = try std.fmt.allocPrint(a, "font{d}_{d}.odttf", .{ fi, ci });
                const rid = try std.fmt.allocPrint(a, "rIdF{d}_{d}", .{ fi, ci });
                try font_table.print(a, "<w:{s} r:id=\"{s}\" w:fontKey=\"{s}\"/>", .{ c[0], rid, guid });
                try font_rels.print(a, "<Relationship Id=\"{s}\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/font\" Target=\"fonts/{s}\"/>\n", .{ rid, name });
                try font_files.append(a, .{ .name = name, .data = try obfuscate(a, data, guid) });
            };
            try font_table.appendSlice(a, "</w:font>\n");
        }
        try font_table.appendSlice(a, "</w:fonts>\n");
        try font_rels.appendSlice(a, "</Relationships>\n");

        // content types
        var ct: std.ArrayList(u8) = .empty;
        try ct.appendSlice(a,
            \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            \\<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            \\<Default Extension="xml" ContentType="application/xml"/>
            \\<Default Extension="png" ContentType="image/png"/>
            \\<Default Extension="jpg" ContentType="image/jpeg"/>
            \\<Default Extension="gif" ContentType="image/gif"/>
            \\<Default Extension="svg" ContentType="image/svg+xml"/>
            \\<Default Extension="odttf" ContentType="application/vnd.openxmlformats-officedocument.obfuscatedFont"/>
            \\<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
            \\<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
            \\<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>
            \\<Override PartName="/word/footnotes.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footnotes+xml"/>
            \\<Override PartName="/word/settings.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"/>
            \\<Override PartName="/word/fontTable.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.fontTable+xml"/>
            \\<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>
            \\<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
            \\<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>
            \\</Types>
            \\
        );

        // the document's relationships
        var rels: std.ArrayList(u8) = .empty;
        try rels.appendSlice(a,
            \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            \\<Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
            \\<Relationship Id="rIdNumbering" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>
            \\<Relationship Id="rIdFootnotes" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footnotes" Target="footnotes.xml"/>
            \\<Relationship Id="rIdSettings" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings" Target="settings.xml"/>
            \\<Relationship Id="rIdFonts" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/fontTable" Target="fontTable.xml"/>
            \\<Relationship Id="rIdFooter" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" Target="footer1.xml"/>
            \\
        );
        for (w.rels.items) |r| {
            try rels.print(a, "<Relationship Id=\"{s}\" Type=\"{s}\" Target=\"", .{ r.id, r.kind });
            try escXml(a, &rels, r.target);
            try rels.appendSlice(a, if (r.external) "\" TargetMode=\"External\"/>\n" else "\"/>\n");
        }
        try rels.appendSlice(a, "</Relationships>\n");

        // properties
        const d = w.doc;
        var core_xml: std.ArrayList(u8) = .empty;
        try core_xml.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:dcterms=\"http://purl.org/dc/terms/\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"><dc:title>");
        try escXml(a, &core_xml, try plain(a, d.str("title")));
        try core_xml.appendSlice(a, "</dc:title><dc:creator>");
        const authors = try core.strings(a, d.meta.get("author"));
        for (authors, 0..) |au, k| {
            if (k > 0) try core_xml.appendSlice(a, ", ");
            try escXml(a, &core_xml, try plain(a, au));
        }
        try core_xml.appendSlice(a, "</dc:creator>");
        if (d.str("subtitle").len > 0) {
            try core_xml.appendSlice(a, "<dc:subject>");
            try escXml(a, &core_xml, try plain(a, d.str("subtitle")));
            try core_xml.appendSlice(a, "</dc:subject>");
        }
        try core_xml.appendSlice(a, "</cp:coreProperties>\n");

        try z.add("[Content_Types].xml", ct.items, .{});
        try z.add("_rels/.rels",
            \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            \\<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
            \\<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
            \\<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
            \\</Relationships>
            \\
        , .{});
        try z.add("docProps/core.xml", core_xml.items, .{});
        try z.add("docProps/app.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\"><Application>zmd</Application></Properties>\n", .{});
        try z.add("word/document.xml", doc_xml.items, .{});
        try z.add("word/_rels/document.xml.rels", rels.items, .{});
        const lang = if (w.doc.str("lang").len > 0) w.doc.str("lang") else w.opts.lang;
        try z.add("word/styles.xml", try std.mem.replaceOwned(u8, a, try styles(a, t), "<w:lang w:val=\"en-US\"/>", try std.fmt.allocPrint(a, "<w:lang w:val=\"{s}\"/>", .{lang})), .{});
        try z.add("word/numbering.xml", try w.numbering(), .{});
        try z.add("word/footnotes.xml", try std.mem.concat(a, u8, &.{ "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:footnotes " ++ namespaces ++ "><w:footnote w:type=\"separator\" w:id=\"-1\"><w:p><w:pPr><w:spacing w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/></w:pPr><w:r><w:separator/></w:r></w:p></w:footnote><w:footnote w:type=\"continuationSeparator\" w:id=\"0\"><w:p><w:pPr><w:spacing w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/></w:pPr><w:r><w:continuationSeparator/></w:r></w:p></w:footnote>\n", w.footnotes.items, "</w:footnotes>\n" }), .{});
        try z.add("word/settings.xml", try std.fmt.allocPrint(a,
            \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            \\<w:settings xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">{s}<w:proofState w:spelling="clean" w:grammar="clean"/><w:defaultTabStop w:val="720"/><w:characterSpacingControl w:val="doNotCompress"/><w:footnotePr><w:footnote w:id="-1"/><w:footnote w:id="0"/></w:footnotePr><m:mathPr><m:mathFont m:val="Cambria Math"/><m:dispDef/><m:wrapIndent m:val="1440"/><m:intLim m:val="subSup"/><m:naryLim m:val="undOvr"/></m:mathPr><w:compat><w:compatSetting w:name="compatibilityMode" w:uri="http://schemas.microsoft.com/office/word" w:val="15"/></w:compat></w:settings>
            \\
        , .{if (w.opts.fonts.len > 0) "<w:embedTrueTypeFonts/>" else ""}), .{});
        try z.add("word/fontTable.xml", font_table.items, .{});
        if (font_files.items.len > 0) try z.add("word/_rels/fontTable.xml.rels", font_rels.items, .{});
        for (font_files.items) |f| try z.add(try std.fmt.allocPrint(a, "word/fonts/{s}", .{f.name}), f.data, .{});
        try z.add("word/footer1.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:ftr " ++ namespaces ++ "><w:p><w:pPr><w:pStyle w:val=\"Footer\"/></w:pPr><w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText xml:space=\"preserve\"> PAGE </w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"separate\"/></w:r><w:r><w:t>1</w:t></w:r><w:r><w:fldChar w:fldCharType=\"end\"/></w:r></w:p></w:ftr>\n", .{});
        for (w.media.items) |m| try z.add(try std.fmt.allocPrint(a, "word/{s}", .{m.name}), m.data, .{});
        return z.finish();
    }

    /// Bullets (•, –, ◦ by depth) and numbers (1., a., i. by depth); a
    /// numbering instance per list, so each ordered list starts afresh.
    fn numbering(w: *Writer) ![]const u8 {
        const a = w.a;
        var o: std.ArrayList(u8) = .empty;
        try o.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:numbering xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">\n");
        const bullets = [_][]const u8{ "\u{2022}", "\u{2013}", "\u{25E6}" };
        const formats = [_][]const u8{ "decimal", "lowerLetter", "lowerRoman" };
        for (0..2) |abs| {
            try o.print(a, "<w:abstractNum w:abstractNumId=\"{d}\"><w:multiLevelType w:val=\"hybridMultilevel\"/>", .{abs});
            for (0..9) |lvl| {
                const left = 360 * (lvl + 1);
                if (abs == 0) {
                    try o.print(a, "<w:lvl w:ilvl=\"{d}\"><w:start w:val=\"1\"/><w:numFmt w:val=\"bullet\"/><w:lvlText w:val=\"{s}\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"{d}\" w:hanging=\"260\"/></w:pPr><w:rPr><w:color w:val=\"{s}\"/></w:rPr></w:lvl>", .{ lvl, bullets[lvl % 3], left, w.opts.theme.muted });
                } else {
                    try o.print(a, "<w:lvl w:ilvl=\"{d}\"><w:start w:val=\"1\"/><w:numFmt w:val=\"{s}\"/><w:lvlText w:val=\"%{d}.\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"{d}\" w:hanging=\"340\"/></w:pPr></w:lvl>", .{ lvl, formats[lvl % 3], lvl + 1, left });
                }
            }
            try o.appendSlice(a, "</w:abstractNum>\n");
        }
        for (w.nums.items, 0..) |n, k| {
            try o.print(a, "<w:num w:numId=\"{d}\"><w:abstractNumId w:val=\"{d}\"/>", .{ k + 1, n.abstract });
            if (n.abstract == 1) try o.print(a, "<w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"{d}\"/></w:lvlOverride>", .{n.start});
            try o.appendSlice(a, "</w:num>\n");
        }
        try o.appendSlice(a, "</w:numbering>\n");
        return o.items;
    }
};

/// Paragraph styles set in the headings' face (by id prefix).
pub const head_styles = [_][]const u8{ "Heading", "Title", "Subtitle", "TOC", "Caption", "TableCaption", "TableHeader", "BoxLabel", "AbstractTitle", "Author", "Date", "Footer", "Kicker", "Eyebrow", "Byline", "Tile", "CardTitle", "Colophon" };

pub const namespaces = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:m=\"http://schemas.openxmlformats.org/officeDocument/2006/math\" xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\" xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"";

// ================================================================ styles

fn halfPts(pt: f32) u32 {
    return @intFromFloat(@round(pt * 2));
}

fn twips(pt: f32) u32 {
    return @intFromFloat(@round(pt * 20));
}

/// The styles part, from the theme.
pub fn styles(a: Allocator, t: Theme) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    const line: u32 = @intFromFloat(@round(t.leading * 240));
    try o.print(a,
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="{0s}" w:hAnsi="{0s}" w:eastAsia="{0s}" w:cs="{0s}"/><w:color w:val="{1s}"/><w:sz w:val="{2d}"/><w:szCs w:val="{2d}"/><w:lang w:val="en-US"/></w:rPr></w:rPrDefault>
        \\<w:pPrDefault><w:pPr><w:spacing w:after="{3d}" w:line="{4d}" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>
        \\
    , .{ t.body_font, t.ink, halfPts(t.size), if (t.indent > 0) 0 else twips(t.after), line });
    const head_fonts = try std.fmt.allocPrint(a, "<w:rFonts w:ascii=\"{0s}\" w:hAnsi=\"{0s}\" w:eastAsia=\"{0s}\" w:cs=\"{0s}\"/>", .{t.head_font});
    const mono_fonts = try std.fmt.allocPrint(a, "<w:rFonts w:ascii=\"{0s}\" w:hAnsi=\"{0s}\" w:eastAsia=\"{0s}\" w:cs=\"{0s}\"/>", .{t.mono_font});
    const jc = if (t.justify) "<w:jc w:val=\"both\"/>" else "";
    const body_ind = if (t.indent > 0) try std.fmt.allocPrint(a, "<w:ind w:firstLine=\"{d}\"/>", .{t.indent}) else "";
    // the headings' face at its strong weight: a family of its own, else bold
    const head_strong = if (t.head_strong_font.len > 0) try std.fmt.allocPrint(a, "<w:rFonts w:ascii=\"{0s}\" w:hAnsi=\"{0s}\" w:eastAsia=\"{0s}\" w:cs=\"{0s}\"/>", .{t.head_strong_font}) else try std.mem.concat(a, u8, &.{ head_fonts, "<w:b/><w:bCs/>" });
    const head_title = if (t.heading_bold) head_strong else head_fonts;
    const body_strong = if (t.strong_font.len > 0) try std.fmt.allocPrint(a, "<w:rFonts w:ascii=\"{0s}\" w:hAnsi=\"{0s}\" w:cs=\"{0s}\"/>", .{t.strong_font}) else "<w:b/><w:bCs/>";

    // paragraph styles: id, name, based on, pPr, rPr, extra flags
    const P = struct { id: []const u8, name: []const u8, based: []const u8 = "Normal", next: []const u8 = "", ppr: []const u8 = "", rpr: []const u8 = "", outline: ?u32 = null };
    var ps: std.ArrayList(P) = .empty;
    try ps.append(a, .{ .id = "Normal", .name = "Normal", .based = "" });
    try ps.append(a, .{ .id = "BodyText", .name = "Body Text", .ppr = try std.mem.concat(a, u8, &.{ body_ind, jc }) });
    try ps.append(a, .{ .id = "FirstParagraph", .name = "First Paragraph", .based = "BodyText", .next = "BodyText", .ppr = "<w:ind w:firstLine=\"0\"/>" });
    try ps.append(a, .{ .id = "Compact", .name = "Compact", .ppr = "<w:spacing w:before=\"20\" w:after=\"40\"/>" });
    try ps.append(a, .{ .id = "ListBody", .name = "List Body", .ppr = try std.fmt.allocPrint(a, "<w:spacing w:after=\"{d}\"/>", .{twips(t.after * 0.6)}) });
    try ps.append(a, .{ .id = "Gap", .name = "Gap", .ppr = "<w:keepNext/><w:spacing w:before=\"0\" w:after=\"0\" w:line=\"160\" w:lineRule=\"exact\"/><w:ind w:firstLine=\"0\"/>", .rpr = "<w:sz w:val=\"8\"/>" });
    try ps.append(a, .{ .id = "Title", .name = "Title", .next = "Subtitle", .ppr = "<w:keepNext/><w:spacing w:before=\"0\" w:after=\"160\" w:line=\"240\" w:lineRule=\"auto\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/><w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ head_title, t.heading_color, halfPts(t.title_size), halfPts(t.title_size) }) });
    try ps.append(a, .{ .id = "Subtitle", .name = "Subtitle", .ppr = "<w:keepNext/><w:spacing w:after=\"200\"/>", .rpr = try std.fmt.allocPrint(a, "<w:color w:val=\"{s}\"/><w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ t.soft, halfPts(t.subtitle_size), halfPts(t.subtitle_size) }) });
    try ps.append(a, .{ .id = "Author", .name = "Author", .ppr = "<w:keepNext/><w:spacing w:after=\"40\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/>", .{ head_fonts, t.muted }) });
    try ps.append(a, .{ .id = "Date", .name = "Date", .ppr = "<w:spacing w:after=\"360\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/>", .{ head_fonts, t.muted }) });
    for (t.heading_sizes, 0..) |sz, k| {
        const before: u32 = switch (k) {
            0 => 480,
            1 => 400,
            2 => 280,
            else => 220,
        };
        const color = if (k >= 4) t.soft else t.heading_color;
        try ps.append(a, .{
            .id = try std.fmt.allocPrint(a, "Heading{d}", .{k + 1}),
            .name = try std.fmt.allocPrint(a, "heading {d}", .{k + 1}),
            .next = "BodyText",
            .ppr = try std.fmt.allocPrint(a, "<w:keepNext/><w:keepLines/><w:spacing w:before=\"{d}\" w:after=\"{d}\" w:line=\"{d}\" w:lineRule=\"auto\"/>", .{ before, if (k < 2) @as(u32, 140) else 80, @min(line, 264) }),
            .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/><w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ head_title, color, halfPts(sz), halfPts(sz) }),
            .outline = @intCast(k),
        });
    }
    try ps.append(a, .{ .id = "BlockText", .name = "Block Text", .ppr = try std.fmt.allocPrint(a, "<w:pBdr><w:left w:val=\"single\" w:sz=\"12\" w:space=\"12\" w:color=\"{s}\"/></w:pBdr><w:ind w:left=\"480\" w:right=\"240\"/>", .{t.line}), .rpr = try std.fmt.allocPrint(a, "<w:color w:val=\"{s}\"/>", .{t.soft}) });
    try ps.append(a, .{ .id = "BoxLabel", .name = "Box Label", .ppr = "<w:keepNext/><w:spacing w:before=\"20\" w:after=\"60\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:caps/><w:color w:val=\"{s}\"/><w:spacing w:val=\"10\"/><w:sz w:val=\"{d}\"/>", .{ head_strong, t.accent, halfPts(t.size * 0.78) }) });
    try ps.append(a, .{ .id = "BoxText", .name = "Box Text", .ppr = "<w:spacing w:after=\"80\"/>" });
    try ps.append(a, .{ .id = "AbstractTitle", .name = "Abstract Title", .ppr = "<w:keepNext/><w:spacing w:before=\"240\" w:after=\"60\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:caps/><w:color w:val=\"{s}\"/><w:spacing w:val=\"10\"/><w:sz w:val=\"{d}\"/>", .{ head_strong, t.accent, halfPts(t.size * 0.8) }) });
    try ps.append(a, .{ .id = "Abstract", .name = "Abstract", .ppr = "<w:ind w:left=\"360\" w:right=\"360\"/>", .rpr = try std.fmt.allocPrint(a, "<w:color w:val=\"{s}\"/>", .{t.soft}) });
    try ps.append(a, .{ .id = "SourceCode", .name = "Source Code", .ppr = try std.fmt.allocPrint(a, "<w:keepLines/><w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{s}\"/><w:spacing w:before=\"60\" w:after=\"200\" w:line=\"250\" w:lineRule=\"auto\"/><w:ind w:left=\"120\" w:right=\"120\"/>", .{t.fill}), .rpr = try std.fmt.allocPrint(a, "{s}<w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ mono_fonts, halfPts(t.size * 0.82), halfPts(t.size * 0.82) }) });
    try ps.append(a, .{ .id = "Figure", .name = "Figure", .ppr = "<w:keepNext/><w:spacing w:before=\"160\" w:after=\"80\" w:line=\"240\" w:lineRule=\"auto\"/><w:jc w:val=\"center\"/>" });
    try ps.append(a, .{ .id = "Caption", .name = "caption", .ppr = "<w:spacing w:before=\"40\" w:after=\"240\"/><w:jc w:val=\"center\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/><w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ head_fonts, t.soft, halfPts(t.size * 0.85), halfPts(t.size * 0.85) }) });
    try ps.append(a, .{ .id = "TableCaption", .name = "Table Caption", .based = "Caption", .ppr = "<w:keepNext/><w:spacing w:before=\"200\" w:after=\"100\"/>" });
    try ps.append(a, .{ .id = "TableText", .name = "Table Text", .ppr = "<w:spacing w:before=\"30\" w:after=\"30\" w:line=\"240\" w:lineRule=\"auto\"/>", .rpr = try std.fmt.allocPrint(a, "<w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ halfPts(t.size * 0.88), halfPts(t.size * 0.88) }) });
    try ps.append(a, .{ .id = "TableHeader", .name = "Table Header", .based = "TableText", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/>", .{ head_strong, t.ink }) });
    try ps.append(a, .{ .id = "DisplayMath", .name = "Display Math", .ppr = try std.fmt.allocPrint(a, "<w:keepLines/><w:tabs><w:tab w:val=\"right\" w:pos=\"9600\"/></w:tabs><w:spacing w:before=\"120\" w:after=\"200\"/><w:jc w:val=\"center\"/>", .{}) });
    try ps.append(a, .{ .id = "DefTerm", .name = "Definition Term", .ppr = "<w:keepNext/><w:spacing w:after=\"40\"/>", .rpr = body_strong });
    try ps.append(a, .{ .id = "Rule", .name = "Rule", .ppr = try std.fmt.allocPrint(a, "<w:pBdr><w:bottom w:val=\"single\" w:sz=\"4\" w:space=\"1\" w:color=\"{s}\"/></w:pBdr><w:spacing w:before=\"120\" w:after=\"240\" w:line=\"120\" w:lineRule=\"exact\"/><w:ind w:left=\"3600\" w:right=\"3600\"/>", .{t.line}) });
    try ps.append(a, .{ .id = "FootnoteText", .name = "footnote text", .ppr = "<w:spacing w:after=\"60\" w:line=\"240\" w:lineRule=\"auto\"/>", .rpr = try std.fmt.allocPrint(a, "<w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/>", .{ halfPts(t.size * 0.82), halfPts(t.size * 0.82) }) });
    try ps.append(a, .{ .id = "Bibliography", .name = "Bibliography", .ppr = "<w:spacing w:after=\"100\"/><w:ind w:left=\"360\" w:hanging=\"360\"/>", .rpr = try std.fmt.allocPrint(a, "<w:sz w:val=\"{d}\"/>", .{halfPts(t.size * 0.92)}) });
    try ps.append(a, .{ .id = "TOCHeading", .name = "TOC Heading", .ppr = "<w:keepNext/><w:spacing w:before=\"360\" w:after=\"120\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:caps/><w:color w:val=\"{s}\"/><w:spacing w:val=\"10\"/><w:sz w:val=\"{d}\"/>", .{ head_strong, t.accent, halfPts(t.size * 0.8) }) });
    for (0..3) |k| try ps.append(a, .{
        .id = try std.fmt.allocPrint(a, "TOC{d}", .{k + 1}),
        .name = try std.fmt.allocPrint(a, "toc {d}", .{k + 1}),
        .ppr = try std.fmt.allocPrint(a, "<w:spacing w:before=\"{d}\" w:after=\"20\"/><w:ind w:left=\"{d}\"/>", .{ if (k == 0) @as(u32, 60) else 0, 300 * k }),
        .rpr = try std.fmt.allocPrint(a, "{s}<w:sz w:val=\"{d}\"/>{s}", .{ head_fonts, halfPts(t.size * (if (k == 0) @as(f32, 0.95) else 0.88)), if (k > 0) try std.fmt.allocPrint(a, "<w:color w:val=\"{s}\"/>", .{t.soft}) else "" }),
    });
    try ps.append(a, .{ .id = "Footer", .name = "footer", .ppr = "<w:jc w:val=\"center\"/>", .rpr = try std.fmt.allocPrint(a, "{s}<w:color w:val=\"{s}\"/><w:sz w:val=\"{d}\"/>", .{ head_fonts, t.muted, halfPts(t.size * 0.78) }) });

    for (ps.items) |p| {
        try o.print(a, "<w:style w:type=\"paragraph\"{s} w:styleId=\"{s}\"><w:name w:val=\"{s}\"/>", .{ if (std.mem.eql(u8, p.id, "Normal")) " w:default=\"1\"" else "", p.id, p.name });
        if (p.based.len > 0) try o.print(a, "<w:basedOn w:val=\"{s}\"/>", .{p.based});
        if (p.next.len > 0) try o.print(a, "<w:next w:val=\"{s}\"/>", .{p.next});
        try o.appendSlice(a, "<w:qFormat/>");
        if (p.ppr.len > 0 or p.outline != null) {
            try o.appendSlice(a, "<w:pPr>");
            try o.appendSlice(a, p.ppr);
            if (p.outline) |l| try o.print(a, "<w:outlineLvl w:val=\"{d}\"/>", .{l});
            try o.appendSlice(a, "</w:pPr>");
        }
        if (p.rpr.len > 0) try o.print(a, "<w:rPr>{s}</w:rPr>", .{p.rpr});
        try o.appendSlice(a, "</w:style>\n");
    }
    // character styles
    try o.print(a, "<w:style w:type=\"character\" w:styleId=\"SecNo\"><w:name w:val=\"Section Number\"/><w:rPr><w:color w:val=\"{s}\"/></w:rPr></w:style>\n", .{t.accent});
    try o.print(a, "<w:style w:type=\"character\" w:styleId=\"VerbatimChar\"><w:name w:val=\"Verbatim Char\"/><w:rPr>{s}<w:sz w:val=\"{d}\"/><w:szCs w:val=\"{d}\"/><w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{s}\"/></w:rPr></w:style>\n", .{ mono_fonts, halfPts(t.size * 0.88), halfPts(t.size * 0.88), t.fill });
    try o.print(a, "<w:style w:type=\"character\" w:styleId=\"Hyperlink\"><w:name w:val=\"Hyperlink\"/><w:rPr><w:color w:val=\"{s}\"/><w:u w:val=\"single\" w:color=\"{s}\"/></w:rPr></w:style>\n", .{ t.accent, t.line });
    try o.appendSlice(a, "<w:style w:type=\"character\" w:styleId=\"FootnoteReference\"><w:name w:val=\"footnote reference\"/><w:rPr><w:vertAlign w:val=\"superscript\"/></w:rPr></w:style>\n");
    // the table style: rules above and below, a rule under the header
    try o.print(a,
        \\<w:style w:type="table" w:styleId="Table"><w:name w:val="Table"/><w:tblPr><w:tblBorders><w:top w:val="single" w:sz="8" w:space="0" w:color="{0s}"/><w:bottom w:val="single" w:sz="8" w:space="0" w:color="{0s}"/><w:insideH w:val="single" w:sz="2" w:space="0" w:color="{1s}"/></w:tblBorders><w:tblCellMar><w:top w:w="40" w:type="dxa"/><w:left w:w="100" w:type="dxa"/><w:bottom w:w="40" w:type="dxa"/><w:right w:w="100" w:type="dxa"/></w:tblCellMar></w:tblPr>
        \\<w:tblStylePr w:type="firstRow"><w:tcPr><w:tcBorders><w:bottom w:val="single" w:sz="6" w:space="0" w:color="{0s}"/></w:tcBorders></w:tcPr></w:tblStylePr></w:style>
        \\
    , .{ t.soft, t.line });
    try o.appendSlice(a, t.extra_styles);
    try o.appendSlice(a, "</w:styles>\n");
    return o.items;
}

// ================================================================ helpers

/// A GUID for an embedded font, unique to the font and cut (and stable).
fn fontGuid(a: Allocator, family: []const u8, ci: usize) ![]const u8 {
    var h: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(try std.fmt.allocPrint(a, "{s}/{d}", .{ family, ci }), &h, .{});
    const x = std.fmt.bytesToHex(h, .upper);
    return std.fmt.allocPrint(a, "{{{s}-{s}-{s}-{s}-{s}}}", .{ x[0..8], x[8..12], x[12..16], x[16..20], x[20..32] });
}

/// Word's font obfuscation: the first 32 bytes XORed with the key, which is
/// the GUID's bytes in reverse order.
fn obfuscate(a: Allocator, data: []const u8, guid: []const u8) ![]const u8 {
    var hex: [32]u8 = undefined;
    var n: usize = 0;
    for (guid) |c| if (std.ascii.isHex(c)) {
        hex[n] = c;
        n += 1;
    };
    var key: [16]u8 = undefined;
    for (0..16) |k| key[k] = std.fmt.parseInt(u8, hex[30 - 2 * k .. 32 - 2 * k], 16) catch 0;
    const out = try a.dupe(u8, data);
    for (0..@min(32, out.len)) |k| out[k] ^= key[k % 16];
    return out;
}

fn extOf(path: []const u8) []const u8 {
    const q = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
    const p = path[0..q];
    const dot = std.mem.lastIndexOfScalar(u8, p, '.') orelse return "";
    return p[dot + 1 ..];
}

/// An image's size in pixels: PNG, GIF, JPEG headers; SVG's width/height or viewBox.
pub fn imageSize(data: []const u8, ext: []const u8) ?[2]f64 {
    if (data.len > 24 and std.mem.startsWith(u8, data, "\x89PNG")) {
        return .{ @floatFromInt(std.mem.readInt(u32, data[16..20], .big)), @floatFromInt(std.mem.readInt(u32, data[20..24], .big)) };
    }
    if (data.len > 10 and std.mem.startsWith(u8, data, "GIF")) {
        return .{ @floatFromInt(std.mem.readInt(u16, data[6..8], .little)), @floatFromInt(std.mem.readInt(u16, data[8..10], .little)) };
    }
    if (data.len > 4 and data[0] == 0xFF and data[1] == 0xD8) {
        var k: usize = 2;
        while (k + 9 < data.len) {
            if (data[k] != 0xFF) return null;
            const marker = data[k + 1];
            const len = std.mem.readInt(u16, data[k + 2 ..][0..2], .big);
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                return .{ @floatFromInt(std.mem.readInt(u16, data[k + 7 ..][0..2], .big)), @floatFromInt(std.mem.readInt(u16, data[k + 5 ..][0..2], .big)) };
            }
            k += 2 + len;
        }
        return null;
    }
    if (std.ascii.eqlIgnoreCase(ext, "svg")) {
        const at = std.mem.indexOf(u8, data, "<svg") orelse return null;
        const gt = std.mem.indexOfScalarPos(u8, data, at, '>') orelse return null;
        const tag = data[at..gt];
        if (attrNum(tag, "width")) |wd| if (attrNum(tag, "height")) |ht| return .{ wd, ht };
        const vb = std.mem.indexOf(u8, tag, "viewBox=\"") orelse return null;
        const v = tag[vb + 9 ..];
        const end = std.mem.indexOfScalar(u8, v, '"') orelse return null;
        var it = std.mem.tokenizeAny(u8, v[0..end], " ,");
        var nums: [4]f64 = undefined;
        var n: usize = 0;
        while (it.next()) |x| : (n += 1) if (n < 4) {
            nums[n] = std.fmt.parseFloat(f64, x) catch return null;
        };
        if (n != 4 or nums[2] <= 0 or nums[3] <= 0) return null;
        return .{ nums[2], nums[3] };
    }
    return null;
}

fn attrNum(tag: []const u8, name: []const u8) ?f64 {
    var k: usize = 0;
    while (std.mem.indexOfPos(u8, tag, k, name)) |at| {
        k = at + name.len;
        if (at == 0 or tag[at - 1] != ' ') continue;
        if (k + 1 >= tag.len or tag[k] != '=' or tag[k + 1] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, tag, k + 2, '"') orelse return null;
        const v = std.mem.trimEnd(u8, tag[k + 2 .. end], "px");
        return std.fmt.parseFloat(f64, v) catch null;
    }
    return null;
}

fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (s) |c| if (c != '*' and c != '_' and c != '`') try o.append(a, c);
    return std.mem.trim(u8, o.items, " ");
}

fn escXml(a: Allocator, o: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try o.appendSlice(a, "&amp;"),
        '<' => try o.appendSlice(a, "&lt;"),
        '>' => try o.appendSlice(a, "&gt;"),
        '"' => try o.appendSlice(a, "&quot;"),
        // Control characters XML 1.0 doesn't allow.
        0...8, 11, 12, 14...31 => {},
        else => try o.append(a, c),
    };
}

// ================================================================== tests

/// The parts of a zip written by `zip.Writer`, inflated.
pub fn unzipForTest(a: Allocator, bytes: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var entries: std.StringHashMapUnmanaged([]const u8) = .empty;
    var k: usize = 0;
    while (k + 30 < bytes.len and std.mem.readInt(u32, bytes[k..][0..4], .little) == 0x04034b50) {
        const method = std.mem.readInt(u16, bytes[k + 8 ..][0..2], .little);
        const csize = std.mem.readInt(u32, bytes[k + 18 ..][0..4], .little);
        const nlen = std.mem.readInt(u16, bytes[k + 26 ..][0..2], .little);
        const name = bytes[k + 30 .. k + 30 + nlen];
        const data = bytes[k + 30 + nlen .. k + 30 + nlen + csize];
        if (method == 8) {
            var in: std.Io.Reader = .fixed(data);
            const dbuf = try a.alloc(u8, std.compress.flate.max_window_len);
            var dc: std.compress.flate.Decompress = .init(&in, .raw, dbuf);
            var got: std.Io.Writer.Allocating = .init(a);
            _ = try dc.reader.streamRemaining(&got.writer);
            try entries.put(a, name, got.written());
        } else try entries.put(a, name, data);
        k += 30 + nlen + csize;
    }
    return entries;
}

test "docx: parts, headings, lists, tables, notes, math, images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\---
        \\title: A *study*
        \\author: [Ann, Bo]
        \\---
        \\
        \\## Start {#start}
        \\
        \\Text with *em*, **strong**, `code`, a note[^n], $x^2$ and [a link](https://example.com), see [@later].
        \\
        \\1. one
        \\2. two
        \\   - nested
        \\
        \\| A | B |
        \\|---|--:|
        \\| x | 1 |
        \\| ^ | 2 |
        \\
        \\: Numbers {#tbl:n}
        \\
        \\## Later {#later}
        \\
        \\![a chart](chart.png)
        \\
        \\$$\frac{a}{b}$$
        \\
        \\```zig
        \\const x = 1;
        \\  y < 2
        \\```
        \\
        \\[^n]: The note & more.
        \\
    , .{});
    const Files = struct {
        fn read(_: ?*anyopaque, path: []const u8) anyerror!?[]const u8 {
            // a 2×1 PNG header is enough to size it
            return if (std.mem.eql(u8, path, "chart.png")) "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\xc8\x00\x00\x00\x64rest" else null;
        }
    };
    const out = try render(a, &d, .{ .files = .{ .read = Files.read }, .fonts = &.{.{ .family = "Face", .regular = "0123456789abcdef0123456789abcdefTAIL" }} });
    const parts = try unzipForTest(a, out.bytes);
    for ([_][]const u8{ "[Content_Types].xml", "_rels/.rels", "word/document.xml", "word/styles.xml", "word/numbering.xml", "word/footnotes.xml", "word/settings.xml", "word/fontTable.xml", "word/media/image1.png", "word/fonts/font0_0.odttf" }) |p|
        if (parts.get(p) == null) {
            std.debug.print("missing part {s}\n", .{p});
            return error.TestUnexpectedResult;
        };
    const doc_xml = parts.get("word/document.xml").?;
    for ([_][]const u8{
        "<w:pStyle w:val=\"Title\"/></w:pPr><w:r><w:t xml:space=\"preserve\">A </w:t></w:r><w:r><w:rPr><w:i/><w:iCs/></w:rPr><w:t xml:space=\"preserve\">study</w:t>",
        "<w:pStyle w:val=\"Heading2\"/>",
        "<w:rStyle w:val=\"SecNo\"/></w:rPr><w:t xml:space=\"preserve\">01</w:t>",
        "<w:rStyle w:val=\"VerbatimChar\"/></w:rPr><w:t xml:space=\"preserve\">code</w:t>",
        "<w:footnoteReference w:id=\"1\"/>",
        "<m:oMath>",
        "<w:hyperlink r:id=\"rId100\">",
        "<w:hyperlink w:anchor=\"later_",
        "<w:numPr><w:ilvl w:val=\"1\"/>",
        "<w:tblHeader/>",
        "<w:vMerge w:val=\"restart\"/>",
        "<w:vMerge/>",
        "Table 1. ",
        "<wp:extent cx=\"1905000\" cy=\"952500\"/>",
        "<m:oMathPara><m:oMath><m:f>",
        "const x = 1;</w:t></w:r><w:r><w:br/></w:r><w:r><w:t xml:space=\"preserve\">  y &lt; 2",
        "TOC \\o",
    }) |want| if (std.mem.indexOf(u8, doc_xml, want) == null) {
        std.debug.print("document.xml missing: {s}\n--- in:\n{s}\n", .{ want, doc_xml });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, parts.get("word/footnotes.xml").?, "The note &amp; more.") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.get("word/numbering.xml").?, "<w:startOverride w:val=\"1\"/>") != null);
    // the font is obfuscated in its first 32 bytes only
    const font = parts.get("word/fonts/font0_0.odttf").?;
    try std.testing.expect(!std.mem.eql(u8, font[0..32], "0123456789abcdef0123456789abcdef") and std.mem.eql(u8, font[32..], "TAIL"));
    // every part that is XML is balanced
    var it = parts.iterator();
    while (it.next()) |e| if (std.mem.endsWith(u8, e.key_ptr.*, ".xml") or std.mem.endsWith(u8, e.key_ptr.*, ".rels")) try expectBalanced(a, e.value_ptr.*);
}

fn expectBalanced(a: Allocator, xml: []const u8) !void {
    var stack: std.ArrayList([]const u8) = .empty;
    var k: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, k, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, xml, lt, '>') orelse return error.TestUnexpectedResult;
        k = gt + 1;
        const tag = xml[lt + 1 .. gt];
        if (tag[0] == '?' or tag[0] == '!') continue;
        if (tag[tag.len - 1] == '/') continue;
        const name_end = std.mem.indexOfAny(u8, tag, " \n") orelse tag.len;
        if (tag[0] == '/') {
            const top = stack.pop() orelse return error.TestUnexpectedResult;
            if (!std.mem.eql(u8, top, tag[1..name_end])) {
                std.debug.print("unbalanced: <{s}> closed by <{s}>\n", .{ top, tag });
                return error.TestUnexpectedResult;
            }
        } else try stack.append(a, tag[0..name_end]);
    }
    try std.testing.expectEqual(@as(usize, 0), stack.items.len);
}

test "docx: a drawn diagram is a picture at its own width, captioned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "```mermaid\ngraph LR\n```\n\n: The flow.\n", .{});
    const Fake = struct {
        fn run(_: *anyopaque, ar: Allocator, items: []const core.DiagramItem) anyerror![]const ?core.Drawn {
            const out = try ar.alloc(?core.Drawn, items.len);
            for (out) |*o| o.* = .{ .svg = "<svg width=\"96\" height=\"48\" viewBox=\"0 0 96 48\"><text>A</text></svg>", .png = "\x89PNG fake" };
            return out;
        }
    };
    var ctx: u8 = 0;
    const out = try render(a, &d, .{ .diagrams = .{ .ctx = &ctx, .renderFn = Fake.run } });
    const parts = try unzipForTest(a, out.bytes);
    const doc = parts.get("word/document.xml").?;
    try std.testing.expect(parts.get("word/media/image1.svg") != null);
    try std.testing.expect(parts.get("word/media/image2.png") != null);
    // the PNG is the picture, the SVG its extension
    try std.testing.expect(std.mem.indexOf(u8, doc, "<a:blip r:embed=\"rId101\"><a:extLst><a:ext uri=\"{96DAC541-7B7A-43D3-8B79-37D633B846F1}\"><asvg:svgBlip xmlns:asvg=\"http://schemas.microsoft.com/office/drawing/2016/SVG/main\" r:embed=\"rId100\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "cx=\"914400\"") != null); // 96 px at 9525 EMU each
    try std.testing.expect(std.mem.indexOf(u8, doc, "Figure 1. ") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "SourceCode") == null);
}

test "docx: code coloured run by run, comments in italic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "```js\nlet s = 'a'\n// b\n```\n", .{});
    var colors: [highlight.kinds.len][]const u8 = @splat("");
    colors[@backingInt(highlight.Kind.keyword)] = "111111";
    colors[@backingInt(highlight.Kind.string)] = "222222";
    colors[@backingInt(highlight.Kind.comment)] = "333333";
    const out = try render(a, &d, .{ .code_colors = colors });
    const parts = try unzipForTest(a, out.bytes);
    const doc = parts.get("word/document.xml").?;
    try std.testing.expect(std.mem.indexOf(u8, doc, "<w:color w:val=\"111111\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "<w:color w:val=\"222222\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "<w:i/><w:color w:val=\"333333\"/>") != null or std.mem.indexOf(u8, doc, "<w:color w:val=\"333333\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "<w:br/>") != null);
}
