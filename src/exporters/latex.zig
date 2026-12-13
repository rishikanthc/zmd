//! LaTeX exporter: a resolved document → vanilla LaTeX.
//!
//! Standard LaTeX for what has a standard form (sectioning, emphasis,
//! lists, `figure`, `longtable`, `\footnote`, math as written), and hook
//! macros for what doesn't, so that a style layer can give them a look
//! without touching the exporter:
//!
//!   ::: name          \begin{zmdblock}{name} … \end{zmdblock}
//!   [text]{.cls}      \zmdspan{cls}{text}
//!   > [!TIP] Title    \begin{zmdblock}{callout-tip}[Title] … \end{zmdblock}
//!
//! A `.sty` styles them with `\zmdDefineBlock{name}{begin}{end}` and
//! `\zmdDefineSpan{cls}{… #1 …}` — the LaTeX counterpart of a stylesheet.
//! Unstyled, a block is its content and a span its text.
//!
//! Numbers are the resolved document's, not LaTeX's: each numbered
//! heading, figure and table sets `\the<counter>` to the `Doc`'s number
//! first, so the PDF shows the same "01", "2.1", "A1" as the HTML and a
//! cross-reference uses the same label text ("Section 01", "Table A1").
//!
//! The preamble uses only packages every TeX distribution ships (amsmath,
//! hyperref, longtable, booktabs, multirow, enumitem, fancyvrb, graphicx,
//! xcolor), and compiles with pdfLaTeX, XeLaTeX or LuaLaTeX.
//!
//!   const out = try zmd.exporters.latex.render(arena, &doc, .{ .standalone = true });

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const doc_mod = @import("../doc/root.zig");
const yaml = @import("../yaml.zig");
const core = @import("core.zig");
const widgets = @import("widgets.zig");
const rawFormat = @import("html.zig").rawFormat;

const Doc = doc_mod.Doc;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;

pub const Extension = core.Extension(Writer);
pub const UrlKind = core.UrlKind;
pub const Resolved = core.Resolved;
pub const UrlResolver = core.UrlResolver;
pub const RawConverter = core.RawConverter;
pub const Output = core.Output;

pub const Options = struct {
    /// Consulted in order before the vanilla rendering of every node.
    extensions: []const Extension = &.{},
    /// Rewrites link and image destinations (to paths TeX can read).
    url: ?UrlResolver = null,
    /// Converts raw blocks for other formats (SVG diagrams) into files to
    /// include; without one they are left out, with a warning.
    raw: ?RawConverter = null,
    /// A whole document (preamble, title, body) rather than the body alone.
    standalone: bool = false,
    document_class: []const u8 = "article",
    class_options: []const u8 = "11pt",
    /// Raw LaTeX after the vanilla preamble: a style's `\usepackage{…}`.
    preamble: []const u8 = "",
    /// Where figures float (`htbp`); `H` keeps them in place (needs the
    /// float package, which a style then loads).
    figure_placement: []const u8 = "htbp",
};

/// Export `d` as LaTeX.
pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var w = Writer.init(arena, d, opts);
    try w.document();
    return w.out.output(d);
}

/// The vanilla preamble: packages, the hook macros, sane defaults.
pub const preamble =
    \\\usepackage{iftex}
    \\\ifPDFTeX
    \\  \usepackage[utf8]{inputenc}
    \\  \usepackage[T1]{fontenc}
    \\  \usepackage{lmodern}
    \\\else
    \\  \usepackage{fontspec}
    \\\fi
    \\\usepackage{amsmath,amssymb}
    \\\usepackage{graphicx}
    \\\usepackage{xcolor}
    \\\usepackage{array,longtable,booktabs,multirow}
    \\\usepackage{enumitem}
    \\\usepackage{fancyvrb}
    \\\usepackage{etoolbox}
    \\\usepackage{xparse}
    \\\usepackage[hidelinks]{hyperref}
    \\\usepackage{bookmark}
    \\\setlength{\parindent}{0pt}
    \\\setlength{\parskip}{0.6\baselineskip plus 2pt}
    \\\setlistdepth{9}
    \\\renewlist{itemize}{itemize}{9}
    \\\setlist[itemize]{label=\textbullet}
    \\\renewlist{enumerate}{enumerate}{9}
    \\\setlist[enumerate]{label=\arabic*.}
    \\\providecommand{\tightlist}{\setlength{\itemsep}{0pt}\setlength{\parskip}{0pt}}
    \\% ---- zmd hooks: a style defines these; unstyled, content passes through.
    \\\makeatletter
    \\\newcommand{\zmdDefineBlock}[3]{\csdef{zmd@block@#1@begin}{#2}\csdef{zmd@block@#1@end}{#3}}
    \\\newcommand{\zmdDefineSpan}[2]{\csdef{zmd@span@#1}##1{#2}}
    \\\NewDocumentEnvironment{zmdblock}{m o}
    \\  {\par\def\zmdtitle{#2}\IfNoValueT{#2}{\def\zmdtitle{}}\ifcsdef{zmd@block@#1@begin}{\csuse{zmd@block@#1@begin}}{}}
    \\  {\ifcsdef{zmd@block@#1@end}{\csuse{zmd@block@#1@end}}{}\par}
    \\\newcommand{\zmdspan}[2]{\ifcsdef{zmd@span@#1}{\csuse{zmd@span@#1}{#2}}{#2}}
    \\% \zmdnum{figure}{A1}: the next \caption or \section shows the resolved number.
    \\\newcommand{\zmdnum}[2]{\csdef{the#1}{#2}}
    \\\newcommand{\zmdstrike}[1]{\begingroup\setbox0\hbox{#1}\rlap{\rule[0.5ex]{\wd0}{0.4pt}}\box0\endgroup}
    \\\newsavebox{\zmd@img}
    \\\newcommand{\zmdgraphic}[2][]{\sbox{\zmd@img}{\includegraphics[#1]{#2}}%
    \\  \ifdim\wd\zmd@img>\linewidth\sbox{\zmd@img}{\resizebox{\linewidth}{!}{\usebox{\zmd@img}}}\fi
    \\  \ifdim\ht\zmd@img>.7\textheight\sbox{\zmd@img}{\resizebox{!}{.7\textheight}{\usebox{\zmd@img}}}\fi
    \\  \usebox{\zmd@img}}
    \\\newcommand{\zmdcaption}[2]{\par\smallskip{\small\textbf{#1.} #2}\par}
    \\\makeatother
    \\% callouts: a title line in a quote; styles redefine callout-<kind>
    \\\newcommand{\zmdcalloutdefault}[1]{\zmdDefineBlock{callout-#1}{\begin{quote}\textbf{\zmdtitle}\par}{\end{quote}}}
    \\\zmdcalloutdefault{note}\zmdcalloutdefault{tip}\zmdcalloutdefault{important}
    \\\zmdcalloutdefault{warning}\zmdcalloutdefault{caution}
    \\
;

pub const Writer = struct {
    a: Allocator,
    doc: *const Doc,
    out: core.Sink,
    opts: Options,
    /// Depth of containers we are inside: floats and `longtable` only at 0.
    nest: u32 = 0,
    /// Inside a table cell: no paragraph breaks, `\newline` impossible in
    /// natural-width columns.
    in_cell: bool = false,
    /// Past the first appendix heading.
    in_appendix: bool = false,
    /// Footnotes already given (by number): later references are marks.
    notes_done: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn init(a: Allocator, d: *const Doc, opts: Options) Writer {
        return .{ .a = a, .doc = d, .out = .{ .a = a }, .opts = opts };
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

    /// Children of a container, one nesting level deeper.
    pub fn nested(w: *Writer, parent: u32) anyerror!void {
        w.nest += 1;
        defer w.nest -= 1;
        try w.blocks(parent);
    }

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

    /// A blank line before a block (a paragraph break), unless the block
    /// is the first thing in the output or in an environment.
    pub fn par(w: *Writer) !void {
        try w.cr();
        const b = w.out.buf.items;
        if (b.len == 0 or (b.len >= 2 and b[b.len - 2] == '\n')) return;
        const line_start = if (std.mem.lastIndexOfScalar(u8, b[0 .. b.len - 1], '\n')) |k| k + 1 else 0;
        if (std.mem.startsWith(u8, b[line_start..], "\\begin{")) return;
        try w.out.byte('\n');
    }

    pub fn warn(w: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try w.out.warn(fmt, args);
    }

    /// Text with LaTeX's special characters escaped.
    pub fn esc(w: *Writer, s: []const u8) !void {
        for (s) |c| switch (c) {
            '\\' => try w.raw("\\textbackslash{}"),
            '{' => try w.raw("\\{"),
            '}' => try w.raw("\\}"),
            '$' => try w.raw("\\$"),
            '&' => try w.raw("\\&"),
            '#' => try w.raw("\\#"),
            '%' => try w.raw("\\%"),
            '_' => try w.raw("\\_"),
            '^' => try w.raw("\\textasciicircum{}"),
            '~' => try w.raw("\\textasciitilde{}"),
            '<' => try w.raw("\\textless{}"),
            '>' => try w.raw("\\textgreater{}"),
            '|' => try w.raw("\\textbar{}"),
            '\n' => try w.out.byte(if (w.in_cell) ' ' else '\n'),
            else => try w.out.byte(c),
        };
    }

    /// A URL for `\href` / `\url`: only what TeX would read as markup.
    pub fn escUrl(w: *Writer, s: []const u8) !void {
        for (try core.unescapeDest(w.a, s)) |c| switch (c) {
            '\\' => try w.raw("\\\\"),
            '#' => try w.raw("\\#"),
            '%' => try w.raw("\\%"),
            '{', '}' => try w.print("\\%{X:0>2}", .{c}),
            ' ' => try w.raw("\\%20"),
            else => try w.out.byte(c),
        };
    }

    /// An id as a `\label` key (letters, digits and `:.-/` kept).
    pub fn labelKey(w: *Writer, id: []const u8) !void {
        for (id) |c| try w.out.byte(if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, ":.-/", c) != null) c else '-');
    }

    /// `\label{id}` (and an anchor for it) when the node has an id.
    pub fn label(w: *Writer, id: []const u8) !void {
        if (id.len == 0) return;
        try w.raw("\\label{");
        try w.labelKey(id);
        try w.raw("}");
    }

    /// An anchor where there is no numbered element to hang a label on.
    pub fn anchor(w: *Writer, id: []const u8) !void {
        if (id.len == 0) return;
        try w.raw("\\phantomsection");
        try w.label(id);
    }

    pub fn pageUrl(w: *Writer, slug: []const u8) ![]const u8 {
        const pattern = w.doc.meta.getStr("url") orelse "{slug}.html";
        return std.mem.replaceOwned(u8, w.a, pattern, "{slug}", slug);
    }

    // ============================================================= inlines

    pub fn pieces(w: *Writer, i: u32, sep: []const u8) !void {
        var c = w.doc.child(i);
        var first = true;
        while (c) |x| : (c = w.doc.next(x)) {
            if (!first) try w.raw(sep);
            first = false;
            try w.esc(w.doc.content(x));
        }
    }

    pub fn defaultInline(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        const src = w.doc.src;
        switch (n.kind) {
            .text => try w.esc(n.content(src)),
            .soft_break => try w.out.byte(if (w.in_cell) ' ' else '\n'),
            .hard_break => try w.raw(if (w.in_cell) " " else "\\newline\n"),
            .emph => try w.wrap("\\emph{", i),
            .strong => try w.wrap("\\textbf{", i),
            .strikethrough => try w.wrap("\\zmdstrike{", i),
            .code_span => {
                try w.raw("\\texttt{");
                try w.pieces(i, " ");
                try w.raw("}");
            },
            .math_span => try w.math(i, false),
            .link => {
                const dest = (try core.resolveUrl(w.a, w.opts.url, .link, n.aux(src))).url;
                if (dest.len > 0 and dest[0] == '#') {
                    try w.raw("\\hyperref[");
                    try w.labelKey(dest[1..]);
                    try w.raw("]{");
                } else {
                    try w.raw("\\href{");
                    try w.escUrl(dest);
                    try w.raw("}{");
                }
                try w.inlines(i);
                try w.raw("}");
            },
            .image => try w.image(i, false),
            .autolink => {
                try w.raw("\\href{");
                if ((n.flags & node.autolink_email) != 0) try w.raw("mailto:");
                if ((n.flags & node.autolink_www) != 0) try w.raw("http://");
                try w.escUrl(n.aux(src));
                try w.raw("}{\\nolinkurl{");
                try w.escUrl(n.content(src));
                try w.raw("}}");
            },
            .wikilink => {
                try w.raw("\\href{");
                try w.escUrl(try w.pageUrl(n.aux(src)));
                try w.raw("}{");
                try w.esc(n.content(src));
                try w.raw("}");
            },
            .footnote_ref => try w.footnoteRef(i),
            .entity => try w.entity(n.content(src)),
            .html_inline => {}, // HTML has no meaning here
            .span => {
                const s = n.aux(src);
                var classes: usize = 0;
                var it = attrs.Iterator.init(s);
                while (it.next() catch null) |x| if (x.kind == .class) {
                    try w.raw("\\zmdspan{");
                    try w.labelKey(x.key);
                    try w.raw("}{");
                    classes += 1;
                };
                const id = doc_mod.idOf(s);
                if (id.len > 0) try w.anchor(id);
                try w.inlines(i);
                for (0..classes) |_| try w.raw("}");
            },
            .xref => try w.xref(i),
            else => {},
        }
    }

    fn wrap(w: *Writer, open: []const u8, i: u32) !void {
        try w.raw(open);
        try w.inlines(i);
        try w.raw("}");
    }

    /// `&amp;` → `\&`: the reference decoded, then escaped.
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

    pub fn footnoteRef(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        if (inf.num.len == 0) return w.esc(w.doc.nodes[i].outer(w.doc.src));
        const num = std.fmt.parseInt(u32, inf.num, 10) catch return;
        if (w.notes_done.contains(num)) return w.print("\\footnotemark[{d}]", .{num});
        try w.notes_done.put(w.a, num, {});
        const note = w.doc.notes.items[num - 1];
        try w.print("\\footnote[{d}]{{", .{num});
        if (note.def != none) {
            const only = if (w.doc.countChildren(note.def) == 1) w.doc.child(note.def) else null;
            if (only != null and w.doc.nodes[only.?].kind == .paragraph) try w.inlines(only.?) else try w.nested(note.def);
        }
        try w.raw("}");
    }

    /// A citation (`[1, p.~4]` linked to the reference list) or a
    /// cross-reference (`Section 01` linked to its target).
    pub fn xref(w: *Writer, i: u32) !void {
        if (w.doc.citesOf(i)) |cites| {
            const numeric = w.doc.cite_style == .numeric;
            try w.raw(if (numeric) "[" else "(");
            for (cites, 0..) |c, k| {
                if (k > 0) try w.raw(if (numeric) ", " else "; ");
                try w.raw("\\hyperlink{ref-");
                try w.labelKey(c.key);
                try w.raw("}{");
                try w.esc(c.text);
                try w.raw("}");
            }
            return w.raw(if (numeric) "]" else ")");
        }
        const id = w.doc.aux(i);
        const text = w.doc.labels.get(id) orelse {
            if (!w.doc.frag) try w.warn("unresolved cross-reference [@{s}]", .{id});
            return w.esc(id);
        };
        try w.raw("\\hyperref[");
        try w.labelKey(id);
        try w.raw("]{");
        // "Section 01" → "Section~01": the number stays with its word
        if (std.mem.lastIndexOfScalar(u8, text, ' ')) |sp| {
            try w.esc(text[0..sp]);
            try w.raw("~");
            try w.esc(text[sp + 1 ..]);
        } else try w.esc(text);
        try w.raw("}");
    }

    /// Math as written: `\( … \)`, `\[ … \]`, or an environment as is.
    pub fn math(w: *Writer, i: u32, display: bool) !void {
        const tex = std.mem.trim(u8, try w.doc.mathTex(i), " \n");
        if (std.mem.startsWith(u8, tex, "\\begin{")) {
            try w.cr();
            try w.raw(tex);
            return w.cr();
        }
        try w.raw(if (display) "\\[\n" else "\\(");
        try w.raw(tex);
        try w.raw(if (display) "\n\\]" else "\\)");
    }

    // ============================================================== blocks

    pub fn defaultBlock(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        switch (n.kind) {
            .paragraph => {
                if (w.doc.isImplicitFigure(i)) return w.implicitFigure(i);
                try w.par();
                try w.anchor(doc_mod.idOf(w.doc.lineAttrs(i)));
                try w.anchor(doc_mod.idOf(w.doc.aux(i)));
                try w.inlines(i);
                try w.cr();
            },
            .heading => try w.heading(i),
            .block_quote => {
                try w.par();
                if (n.flags == 0) {
                    try w.raw("\\begin{quote}\n");
                    try w.nested(i);
                    try w.cr();
                    return w.raw("\\end{quote}\n");
                }
                const kind = @tagName(@as(node.Callout, @fromBackingInt(@intCast(n.flags))));
                // `[{…}]`: braces keep a `]` in the title inside the optional argument.
                try w.print("\\begin{{zmdblock}}{{callout-{s}}}[{{", .{kind});
                if (n.aux_len > 0) try w.esc(w.doc.aux(i)) else {
                    try w.out.byte(std.ascii.toUpper(kind[0]));
                    try w.esc(kind[1..]);
                }
                try w.raw("}]\n");
                try w.nested(i);
                try w.cr();
                try w.raw("\\end{zmdblock}\n");
            },
            .list => try w.list(i),
            .code_block => try w.codeBlock(i),
            .math_block => {
                try w.par();
                try w.anchor(doc_mod.idOf(w.doc.lineAttrs(i)));
                try w.math(i, true);
                try w.cr();
                const cap = w.doc.info[i].caption;
                if (cap != none) {
                    try w.raw("{\\small ");
                    try w.inlines(cap);
                    try w.raw("}\n");
                }
            },
            .thematic_break => {
                try w.par();
                try w.raw("\\noindent\\rule{\\linewidth}{0.4pt}\n");
            },
            .html_block => try w.rawBlock("html", try w.codeText(i)),
            .table => try w.table(i),
            .caption => {
                if (w.doc.info[i].role != .none) return; // written by its block
                try w.par();
                try w.raw("{\\small ");
                try w.inlines(i);
                try w.raw("}\n");
            },
            .def_list => try w.defList(i),
            .div => try w.div(i),
            .footnote_def => {}, // written where it is referenced
            else => {}, // frontmatter, link_def, attributes
        }
    }

    /// `#` part, `##` section … `######` subparagraph; numbered as the
    /// document numbered it, starred when it isn't.
    pub fn heading(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const level = n.flags & 7;
        const inf = w.doc.info[i];
        const cmds = [_][]const u8{ "part", "section", "subsection", "subsubsection", "paragraph", "subparagraph" };
        const cmd = cmds[@min(level, 6) - 1];
        const at = w.doc.aux(i);
        try w.par();
        // The document letters appendices (A, B …): LaTeX switches once.
        if (level == 2 and inf.num.len > 0 and std.ascii.isUpper(inf.num[0]) and !w.in_appendix) {
            w.in_appendix = true;
            try w.raw("\\appendix\n");
        }
        if (inf.num.len > 0) {
            try w.print("\\zmdnum{{{s}}}{{", .{cmd});
            try w.esc(inf.num);
            try w.print("}}\\{s}", .{cmd});
            if (attrs.Iterator.get(at, "toc")) |short| {
                try w.raw("[{");
                try w.esc(short);
                try w.raw("}]");
            }
        } else try w.print("\\{s}*", .{cmd});
        try w.raw("{");
        try w.inlines(i);
        try w.raw("}");
        try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(at));
        try w.raw("\n");
    }

    pub fn list(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const ordered = (n.flags & node.list_ordered) != 0;
        const tight = (n.flags & node.list_tight) != 0;
        try w.par();
        try w.raw(if (ordered) "\\begin{enumerate}" else "\\begin{itemize}");
        if (ordered and n.aux_off != 1) try w.print("[start={d}]", .{n.aux_off});
        try w.raw("\n");
        // a hook, like Pandoc's: a style decides what tight means
        if (tight) try w.raw("\\tightlist\n");
        var c = w.doc.child(i);
        while (c) |item| : (c = w.doc.next(item)) {
            const f = w.doc.nodes[item].flags;
            if ((f & node.item_task) != 0) {
                try w.raw(if ((f & node.item_checked) != 0) "\\item[$\\boxtimes$] " else "\\item[$\\square$] ");
            } else try w.raw("\\item ");
            w.nest += 1;
            var first = true;
            var b = w.doc.child(item);
            while (b) |x| : (b = w.doc.next(x)) {
                // the first paragraph starts on the \item line
                if (first and w.doc.nodes[x].kind == .paragraph and !w.doc.isImplicitFigure(x)) try w.inlines(x) else try w.block(x);
                first = false;
            }
            w.nest -= 1;
            try w.cr();
        }
        try w.raw(if (ordered) "\\end{enumerate}\n" else "\\end{itemize}\n");
    }

    pub fn codeText(w: *Writer, i: u32) ![]const u8 {
        return w.doc.codeTextAlloc(w.a, i);
    }

    /// A `Verbatim` block; ```` ```{=latex} ```` (or `{=tex}`) is passed
    /// through, other `{=format}` blocks are for other exporters.
    pub fn codeBlock(w: *Writer, i: u32) !void {
        const info = std.mem.trim(u8, w.doc.aux(i), " \t");
        try w.par();
        if (rawFormat(info)) |fmt| {
            if (std.mem.eql(u8, fmt, "latex") or std.mem.eql(u8, fmt, "tex")) return w.raw(try w.codeText(i));
            return w.rawBlock(fmt, try w.codeText(i));
        }
        const text = try w.codeText(i);
        // Verbatim ends at the first line that is its own end: the rest of
        // the block would be read as LaTeX.
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " \t"), "\\end{Verbatim}")) {
            try w.warn("a code block contains \\end{{Verbatim}}, which ends it early in LaTeX", .{});
            break;
        };
        try w.raw("\\begin{Verbatim}[fontsize=\\small]\n");
        try w.raw(text);
        try w.raw("\\end{Verbatim}\n");
    }

    /// A raw block for another format: through the converter (an SVG
    /// diagram becomes a PDF to include), else left out with a warning.
    pub fn rawBlock(w: *Writer, format: []const u8, text: []const u8) !void {
        if (w.opts.raw) |rc| if (try rc.convert(rc.ctx, format, text)) |path| {
            try w.raw("\\zmdgraphic[width=\\linewidth]{");
            try w.raw(path);
            return w.raw("}\n");
        };
        if (std.mem.trim(u8, text, " \n").len > 0) try w.warn("a raw {s} block was left out of the LaTeX", .{format});
    }

    pub fn defList(w: *Writer, i: u32) !void {
        try w.par();
        try w.raw("\\begin{description}\n");
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) {
            if (w.doc.nodes[x].kind == .def_term) {
                try w.raw("\\item[{");
                try w.inlines(x);
                try w.raw("}] ");
            } else {
                try w.nested(x);
                try w.cr();
            }
        }
        try w.raw("\\end{description}\n");
    }

    // ============================================================== images

    /// Raster and PDF images; others (SVG, WebP, GIF) TeX can't include.
    pub fn includable(path: []const u8) bool {
        const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".pdf", ".eps" };
        const cut = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
        for (exts) |e| if (std.ascii.endsWithIgnoreCase(path[0..cut], e)) return true;
        return false;
    }

    /// `\zmdgraphic` (scaled down to the line width when wider); `width=`
    /// in pixels becomes points at 96 dpi.
    pub fn image(w: *Writer, i: u32, in_figure: bool) !void {
        _ = in_figure;
        const r = try core.resolveUrl(w.a, w.opts.url, .image, w.doc.aux(i));
        if (!includable(r.url)) {
            try w.warn("image {s}: LaTeX can include PNG, JPEG and PDF; left out", .{r.url});
            try w.raw("\\fbox{\\small ");
            const alt = try w.doc.plainText(i);
            try w.esc(if (alt.len > 0) alt else std.fs.path.basename(r.url));
            return w.raw("}");
        }
        try w.raw("\\zmdgraphic");
        const ia = w.doc.imageAttrs(i);
        if (attrs.Iterator.get(ia, "width")) |px| if (std.fmt.parseFloat(f64, std.mem.trimEnd(u8, px, "px")) catch null) |v| {
            try w.print("[width={d:.1}pt]", .{v * 0.75});
        };
        try w.raw("{");
        try w.raw(try core.unescapeDest(w.a, r.url));
        try w.raw("}");
    }

    /// Caption, number and label of figure `i`: `\caption` in a float,
    /// a caption line with the counter stepped otherwise.
    pub fn figureCaption(w: *Writer, i: u32, counter: []const u8, word: []const u8) !void {
        const inf = w.doc.info[i];
        if (inf.caption == none) return w.anchor(inf.id);
        try w.cr();
        try w.print("\\zmdnum{{{s}}}{{", .{counter});
        try w.esc(inf.num);
        try w.raw("}");
        if (w.nest == 0) {
            try w.raw("\\caption{");
            try w.inlines(inf.caption);
            try w.raw("}");
        } else {
            try w.print("\\refstepcounter{{{s}}}\\zmdcaption{{{s}~", .{ counter, word });
            try w.esc(inf.num);
            try w.raw("}{");
            try w.inlines(inf.caption);
            try w.raw("}");
        }
        try w.label(inf.id);
        try w.raw("\n");
    }

    /// Open a figure: a float at the top level, a centred group inside a
    /// container (floats can't live there).
    pub fn beginFigure(w: *Writer) !void {
        try w.par();
        if (w.nest == 0) try w.print("\\begin{{figure}}[{s}]\n\\centering\n", .{w.opts.figure_placement}) else try w.raw("\\begin{center}\n");
    }

    pub fn endFigure(w: *Writer) !void {
        try w.cr();
        try w.raw(if (w.nest == 0) "\\end{figure}\n" else "\\end{center}\n");
    }

    pub fn implicitFigure(w: *Writer, i: u32) !void {
        try w.beginFigure();
        try w.image(w.doc.loneImage(i).?, true);
        try w.figureCaption(i, "figure", "Figure");
        try w.endFigure();
    }

    // ================================================================ divs

    /// `figure`, `abstract` and `references` as LaTeX has them; any other
    /// `::: name` is a `zmdblock` for a style to define.
    pub fn div(w: *Writer, i: u32) anyerror!void {
        const name = w.doc.divName(i);
        const inf = w.doc.info[i];
        if (std.mem.eql(u8, name, "figure")) {
            try w.beginFigure();
            w.nest += 1;
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (x != inf.caption) try w.block(x);
            w.nest -= 1;
            try w.figureCaption(i, "figure", "Figure");
            return w.endFigure();
        }
        if (std.mem.eql(u8, name, "abstract")) {
            try w.par();
            try w.raw("\\begin{abstract}");
            try w.anchor(inf.id);
            try w.raw("\n");
            try w.nested(i);
            try w.cr();
            return w.raw("\\end{abstract}\n");
        }
        if (std.mem.eql(u8, name, "references")) return w.references();
        if (std.mem.eql(u8, name, "widget")) {
            // its code, style and data are the web's: the fallback, if any
            if (!widgets.hasFallback(w.doc, i)) return;
            try w.beginBlock(i, name);
            w.nest += 1;
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (!widgets.isPart(w.doc, x)) try w.block(x);
            w.nest -= 1;
            return w.endBlock();
        }
        try w.beginBlock(i, name);
        try w.nested(i);
        try w.endBlock();
    }

    /// `\begin{zmdblock}{name}[title]` plus the container's anchor.
    pub fn beginBlock(w: *Writer, i: u32, name: []const u8) !void {
        try w.par();
        try w.raw("\\begin{zmdblock}{");
        try w.labelKey(name);
        try w.raw("}");
        const da = w.doc.divAttrs(i);
        if (attrs.Iterator.get(da, "title")) |t| {
            try w.raw("[{");
            try w.esc(t);
            try w.raw("}]");
        }
        try w.anchor(doc_mod.idOf(da));
        try w.raw("\n");
    }

    pub fn endBlock(w: *Writer) !void {
        try w.cr();
        try w.raw("\\end{zmdblock}\n");
    }

    pub fn firstChildOfKind(w: *const Writer, i: u32, kind: Kind) ?u32 {
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) if (w.doc.nodes[x].kind == kind) return x;
        return null;
    }

    // ============================================================== tables

    /// A table's columns: natural `l`/`c`/`r` when it fits the line, else
    /// wrapping `p{…}` columns, each at least as wide as its longest word
    /// and otherwise sized by its content.
    pub const Columns = struct {
        aligns: []const node.Align,
        /// Share of the line width per column; empty when natural.
        fracs: []const f64,
        /// The columns' minimum widths (their longest words) exceed the
        /// line: the table needs more room or smaller type.
        overflow: bool = false,

        fn ragged(al: node.Align) []const u8 {
            return switch (al) {
                .center => "\\centering",
                .right => "\\raggedleft",
                else => "\\raggedright",
            };
        }

        fn letter(al: node.Align) []const u8 {
            return switch (al) {
                .center => "c",
                .right => "r",
                else => "l",
            };
        }

        /// The spec of `k` columns from `ci` (one column, or a `\multicolumn`).
        pub fn spec(c: Columns, a: Allocator, ci: usize, k: usize) ![]const u8 {
            if (c.fracs.len == 0) return letter(c.aligns[ci]);
            var f: f64 = 0;
            for (c.fracs[ci..][0..k]) |x| f += x;
            // each column takes its share of the line, padding included; a
            // cell's text is that less its own padding
            return std.fmt.allocPrint(a, ">{{{s}\\arraybackslash}}p{{\\dimexpr{d:.3}\\linewidth-2\\tabcolsep\\relax}}", .{ ragged(c.aligns[ci]), f });
        }

        pub fn wraps(c: Columns) bool {
            return c.fracs.len > 0;
        }
    };

    pub const ColumnOptions = struct {
        /// Always wrapping columns that span the line (a style whose tables
        /// are full width), natural widths scaled up when they fit.
        fill: bool = false,
        /// The line, in characters of the table's type.
        line: f64 = 80,
    };

    pub fn columns(w: *Writer, i: u32, g: Doc.Grid, opt: ColumnOptions) !Columns {
        const fill = opt.fill;
        const ncols: usize = w.doc.nodes[i].flags;
        const longest = try w.a.alloc(usize, ncols); // whole cell
        const word = try w.a.alloc(usize, ncols); // longest unbreakable word
        @memset(longest, 3);
        @memset(word, 3);
        for (g.rows) |cells| for (cells, 0..) |cell, ci| {
            if (cell.hidden or cell.node == none or cell.colspan > 1) continue;
            const text = try w.doc.plainText(cell.node);
            longest[ci] = @max(longest[ci], chars(text));
            var it = std.mem.tokenizeAny(u8, text, " \t\n");
            while (it.next()) |t| word[ci] = @max(word[ci], chars(t));
        };
        const aligns = try w.a.alloc(node.Align, ncols);
        const first_row = if (g.rows.len > 0) g.rows[0] else &.{};
        for (aligns, 0..) |*al, ci| al.* = if (ci < first_row.len and first_row[ci].node != none) @fromBackingInt(@intCast(w.doc.nodes[first_row[ci].node].flags)) else .none;
        // Widths in characters of the line, padding included.
        const line: f64 = opt.line;
        var natural: f64 = 0;
        for (longest) |x| natural += @floatFromInt(x + 3);
        if (natural <= line) {
            if (!fill) return .{ .aligns = aligns, .fracs = &.{} };
            const fracs = try w.a.alloc(f64, ncols);
            for (fracs, longest) |*f, x| f.* = @as(f64, @floatFromInt(x + 3)) / natural;
            return .{ .aligns = aligns, .fracs = fracs };
        }
        // Water-filling: a column that fits its fair share keeps its natural
        // width; the rest share what is left by content, each at least as
        // wide as its longest word.
        const width = try w.a.alloc(f64, ncols);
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
        for (longest, 0..) |x, ci| if (!fixed[ci]) {
            // capitals and figures run wider than an average character
            const floor: f64 = @as(f64, @floatFromInt(word[ci])) * 1.35 + 3;
            width[ci] = @max(floor, left * @as(f64, @floatFromInt(@min(x, 60))) / weight_sum);
        };
        // No column narrower than its longest word (capitals and figures
        // run wide); a too-wide table gives up only what is above the floors.
        const floor = try w.a.alloc(f64, ncols);
        var floors: f64 = 0;
        for (floor, word, 0..) |*f, x, ci| {
            f.* = @as(f64, @floatFromInt(x)) * 1.35 + 3;
            width[ci] = @max(width[ci], f.*);
            floors += f.*;
        }
        var total: f64 = 0;
        for (width) |x| total += x;
        if (total > line) {
            const room = line - floors;
            for (width, floor) |*x, f| x.* = if (room > 0) f + (x.* - f) * room / (total - floors) else f * line / floors;
            total = line;
        }
        const fracs = try w.a.alloc(f64, ncols);
        for (fracs, width) |*f, x| f.* = x / (if (fill) total else @max(total, line));
        return .{ .aligns = aligns, .fracs = fracs, .overflow = floors > line };
    }

    fn chars(s: []const u8) usize {
        return std.unicode.utf8CountCodepoints(s) catch s.len;
    }

    /// `longtable` at the top level (it breaks across pages), `tabular`
    /// inside containers; booktabs rules; merged cells as `\multicolumn` /
    /// `\multirow`; the caption as `\caption` (top level) or a line.
    pub fn table(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        const g = try w.doc.grid(i);
        const cols = try w.columns(i, g, .{});
        const long = w.nest == 0;
        try w.par();
        if (inf.caption != none) {
            try w.raw("\\zmdnum{table}{");
            try w.esc(inf.num);
            try w.raw("}\n");
        }
        if (!long) try w.raw("\\begin{center}\n");
        try w.raw(if (long) "\\begin{longtable}{" else "\\begin{tabular}{");
        for (0..cols.aligns.len) |ci| try w.raw(try cols.spec(w.a, ci, 1));
        try w.raw("}\n");
        if (long and inf.caption != none) {
            try w.raw("\\caption{");
            try w.inlines(inf.caption);
            try w.raw("}");
            try w.label(inf.id);
            try w.raw("\\\\\n");
        }
        try w.raw("\\toprule\n");
        for (g.rows, 0..) |cells, ri| {
            var first = true;
            for (cells, 0..) |cell, ci| {
                if (cell.hidden) {
                    // under a rowspan: an empty cell; left of a colspan: nothing
                    if (cell.node != none and std.mem.eql(u8, std.mem.trim(u8, w.doc.content(cell.node), " "), "^")) {
                        if (!first) try w.raw(" & ");
                        first = false;
                    }
                    continue;
                }
                if (!first) try w.raw(" & ");
                first = false;
                if (cell.colspan > 1) try w.print("\\multicolumn{{{d}}}{{{s}}}{{", .{ cell.colspan, try cols.spec(w.a, ci, cell.colspan) });
                // in a wrapping column, a merged cell wraps at the column's width
                if (cell.rowspan > 1) try w.print("\\multirow{{{d}}}{{{s}}}{{", .{ cell.rowspan, if (cols.wraps()) "=" else "*" });
                if (ri == 0) try w.raw("\\textbf{");
                w.in_cell = true;
                try w.inlines(cell.node);
                w.in_cell = false;
                if (ri == 0) try w.raw("}");
                if (cell.rowspan > 1) try w.raw("}");
                if (cell.colspan > 1) try w.raw("}");
            }
            try w.raw(" \\\\\n");
            if (ri == 0) try w.raw(if (long) "\\midrule\n\\endhead\n" else "\\midrule\n");
        }
        try w.raw("\\bottomrule\n");
        try w.raw(if (long) "\\end{longtable}\n" else "\\end{tabular}\n");
        if (!long) {
            if (inf.caption != none) {
                try w.raw("\\refstepcounter{table}\\zmdcaption{Table~");
                try w.esc(inf.num);
                try w.raw("}{");
                try w.inlines(inf.caption);
                try w.raw("}");
                try w.label(inf.id);
                try w.raw("\n");
            }
            try w.raw("\\end{center}\n");
        }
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
        try w.raw("\\section*{References}\\phantomsection\\label{refs}\n");
        const numeric = w.doc.cite_style == .numeric;
        try w.raw(if (numeric) "\\begin{enumerate}[label={[\\arabic*]},leftmargin=*]\n" else "\\begin{itemize}[label={},leftmargin=1.5em,itemindent=-1.5em]\n");
        for (w.doc.refs.items) |r| {
            try w.raw("\\item \\hypertarget{ref-");
            try w.labelKey(r.key);
            try w.raw("}{}");
            try w.refEntry(r);
            try w.raw("\n");
        }
        try w.raw(if (numeric) "\\end{enumerate}\n" else "\\end{itemize}\n");
    }

    /// Author (Year). \emph{Title}. Container. Publisher. Note. URL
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
            if (part.em) try w.raw("\\emph{");
            try w.esc(std.mem.trimEnd(u8, part.text, "."));
            if (part.em) try w.raw("}");
        };
        if (!first) try w.raw(".");
        if (r.url.len > 0) {
            try w.raw(" \\url{");
            try w.escUrl(r.url);
            try w.raw("}");
        }
    }

    // ============================================================ document

    /// `\documentclass` … `\begin{document}`: the class, the vanilla
    /// preamble, the style's, and the title from the metadata.
    pub fn beginDocument(w: *Writer) !void {
        const d = w.doc;
        try w.print("\\documentclass[{s}]{{{s}}}\n", .{ w.opts.class_options, w.opts.document_class });
        try w.raw(preamble);
        try w.raw(w.opts.preamble);
        try w.cr();
        if (d.str("title").len > 0) {
            try w.raw("\\title{");
            try w.fragment(d.str("title"));
            if (d.str("subtitle").len > 0) {
                try w.raw("\\\\[0.5ex]\\large ");
                try w.fragment(d.str("subtitle"));
            }
            try w.raw("}\n\\author{");
            for (try core.strings(w.a, d.meta.get("author")), 0..) |au, k| {
                if (k > 0) try w.raw(" \\and ");
                try w.fragment(au);
            }
            try w.raw("}\n\\date{");
            try w.esc(d.str("date"));
            try w.raw("}\n");
        }
        try w.raw("\\hypersetup{pdftitle={");
        try w.esc(d.str("title"));
        try w.raw("}}\n\\begin{document}\n");
    }

    pub fn standaloneDocument(w: *Writer) !void {
        try w.beginDocument();
        if (w.doc.str("title").len > 0) try w.raw("\\maketitle\n");
        if (std.mem.eql(u8, w.doc.str("toc"), "true")) try w.raw("\\tableofcontents\n");
        try w.body();
        try w.cr();
        try w.raw("\\end{document}\n");
    }
};

// ================================================================== tests

fn expectHas(h: []const u8, wants: []const []const u8) !void {
    for (wants) |want| if (std.mem.indexOf(u8, h, want) == null) {
        std.debug.print("missing: {s}\n--- in:\n{s}\n", .{ want, h });
        return error.TestUnexpectedResult;
    };
}

test "latex: the dialect in vanilla LaTeX" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\---
        \\title: A *Paper*
        \\author: [Ann, Bo]
        \\---
        \\## Intro
        \\
        \\Costs $5 & 10% of a_b, **bold** and ~~gone~~, see [@tab1][^n].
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
        \\::: aside
        \\Body [span]{.hl}.
        \\:::
        \\
        \\- [x] done
        \\
        \\```{=latex}
        \\\newpage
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
        "\\documentclass[11pt]{article}",
        "\\title{A \\emph{Paper}}\n\\author{Ann \\and Bo}",
        "\\maketitle",
        "\\zmdnum{section}{01}\\section{Intro}\\label{s1}",
        "Costs \\$5 \\& 10\\% of a\\_b, \\textbf{bold} and \\zmdstrike{gone}, see \\hyperref[tab1]{Table~1}\\footnote[1]{A note.}.",
        "\\begin{zmdblock}{callout-tip}[{Tip}]\nHi.\n\\end{zmdblock}",
        "\\zmdnum{table}{1}\n\\begin{longtable}{lr}\n\\caption{Caption.}\\label{tab1}\\\\",
        "\\multirow{2}{*}{x} & 1 \\\\\n & 2 \\\\",
        "\\begin{zmdblock}{aside}\nBody \\zmdspan{hl}{span}.\n\\end{zmdblock}",
        "\\item[$\\boxtimes$] done",
        "\n\\newpage\n",
        "\\[\nE = mc^2\n\\]",
        "\\end{document}",
    });
    try std.testing.expectEqual(@as(usize, 0), out.warnings.len);
}

test "latex: figures float at the top level, not inside containers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\![Recall](r.png){width=400}
        \\
        \\: Recall rises.
        \\
        \\::: box
        \\![](s.png)
        \\
        \\: Inside.
        \\:::
        \\
        \\![](v.svg)
        \\
    , .{});
    const out = try render(a, &d, .{});
    try expectHas(out.bytes, &.{
        "\\begin{figure}[htbp]\n\\centering\n\\zmdgraphic[width=300.0pt]{r.png}\n\\zmdnum{figure}{1}\\caption{Recall rises.}\\label{fig1}\n\\end{figure}",
        "\\begin{center}\n\\zmdgraphic{s.png}\n\\zmdnum{figure}{2}\\refstepcounter{figure}\\zmdcaption{Figure~2}{Inside.}\\label{fig2}",
        "\\fbox{\\small v.svg}",
    });
    try std.testing.expectEqual(@as(usize, 1), out.warnings.len); // the SVG
}

test "latex: an extension styles a container" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "::: card\nHi.\n:::\n", .{});
    const Flavor = struct {
        fn card(_: ?*anyopaque, w: *Writer, i: u32) anyerror!void {
            try w.raw("\\begin{mycard}\n");
            try w.nested(i);
            try w.raw("\\end{mycard}\n");
        }
    };
    const out = try render(a, &d, .{ .extensions = &.{.{ .containers = &.{.{ .name = "card", .render = Flavor.card }} }} });
    try expectHas(out.bytes, &.{"\\begin{mycard}\nHi.\n\\end{mycard}"});
}
