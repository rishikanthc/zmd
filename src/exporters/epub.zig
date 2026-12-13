//! EPUB 3 (reflowable), on the HTML exporter: the document is rendered by
//! `html.Writer` (so the HTML's extensions flavor it too), made XHTML, split
//! into one file per top-level section, and packaged with its images, a
//! stylesheet, fonts, a navigation document and an NCX (for older readers
//! and Kindle's converter).
//!
//!   - math is MathML (`texmath`), which EPUB 3 readers typeset natively;
//!   - footnotes are linked both ways and marked `noteref` / `footnote`, so
//!     readers that can (Kindle, Apple Books, Kobo) show them as pop-ups;
//!   - a raw SVG block becomes an SVG image file (`<img>`), the form every
//!     reader displays; images come from `Options.files` (else a placeholder);
//!   - links between sections point at the file that now holds their target.
//!
//!   const out = try epub.render(arena, &doc, .{ .files = reader, .css = my_css });
//!   // out.bytes: the .epub

const std = @import("std");
const node = @import("../node.zig");
const doc_mod = @import("../doc/root.zig");
const yaml = @import("../yaml.zig");
const core = @import("core.zig");
const html = @import("html.zig");
const xhtml = @import("xhtml.zig");
const zip = @import("zip.zig");
const texmath = @import("texmath.zig");

const Doc = doc_mod.Doc;
const Allocator = std.mem.Allocator;
const Writer = html.Writer;

pub const FileReader = core.FileReader;

/// A file packaged as is, under `OEBPS/` (a font: `fonts/x.ttf`).
pub const File = struct { path: []const u8, data: []const u8 };

pub const Options = struct {
    /// The HTML exporter's extensions: the book's components and headings.
    extensions: []const html.Extension = &.{},
    files: ?FileReader = null,
    /// The book's stylesheet (`style.css`).
    css: []const u8 = default_css,
    /// Fonts the stylesheet's `@font-face` rules name (by `path`).
    fonts: []const File = &.{},
    /// `<body class="…">` on every page.
    body_class: []const u8 = "",
    /// Writes the title page's XHTML body (default: title, subtitle, author, date).
    title_page: ?TitlePage = null,
    /// TeX → MathML (default: `texmath`).
    math: ?core.MathRenderer = null,
    /// Draws ```` ```mermaid ```` blocks as SVG; without one they stay code.
    diagrams: ?core.DiagramRenderer = null,
    /// Colour code (the HTML exporter's `highlight`; the stylesheet colours `.hl-*`).
    highlight: bool = false,
    lang: []const u8 = "en",
    /// CSS for SVG figures' text, put inside each (an SVG shown as an image
    /// can't reach the book's fonts: name generic families here).
    svg_css: []const u8 = "",
    /// `dcterms:modified` (default: the document's `date:`, else a fixed one,
    /// so the same source makes the same book).
    modified: []const u8 = "",
};

pub const TitlePage = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (ctx: ?*anyopaque, w: *Writer) anyerror!void,
};

pub const default_css =
    \\body { margin: 0 1em; line-height: 1.45; }
    \\h1, h2, h3, h4 { line-height: 1.2; page-break-after: avoid; }
    \\h1.title { margin-top: 3em; }
    \\figure, table, pre { page-break-inside: avoid; }
    \\img { max-width: 100%; }
    \\img.svg { width: 100%; }
    \\figure.diagram { text-align: center; }
    \\table { border-collapse: collapse; margin: 1em 0; }
    \\th, td { border-bottom: 1px solid #999; padding: 0.2em 0.4em; text-align: left; vertical-align: top; }
    \\pre { white-space: pre-wrap; font-size: 0.85em; }
    \\.eq { text-align: center; margin: 1em 0; }
    \\
;

/// Export `d` as an EPUB 3 book.
pub const Output = core.Output;

pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var b: Book = .{ .a = arena, .opts = opts };
    return b.build(d);
}

const Chapter = struct { file: []const u8, title: []const u8, body: []const u8, ids: std.StringHashMapUnmanaged(void) = .empty };
const Resource = struct { path: []const u8, media: []const u8, data: []const u8, id: []const u8 };

const Book = struct {
    a: Allocator,
    opts: Options,
    resources: std.ArrayList(Resource) = .empty,
    /// Images already packaged, by the path the document gives.
    images: std.StringHashMapUnmanaged([]const u8) = .empty,
    missing: ?[]const u8 = null,
    warnings: std.ArrayList([]const u8) = .empty,

    fn build(b: *Book, d: *const Doc) !core.Output {
        const a = b.a;
        // the book's own extension first: SVG blocks become image files
        const exts = try std.mem.concat(a, html.Extension, &.{ &.{.{ .ctx = b, .block = svgBlock }}, b.opts.extensions });
        var mr: MathCtx = .{};
        var w = try Writer.init(a, d, .{
            .extensions = exts,
            .url = .{ .ctx = b, .resolve = resolve },
            .math = b.opts.math orelse .{ .ctx = &mr, .renderFn = MathCtx.run },
            // no scripts in a book: a widget is its fallback
            .widgets = .{ .enabled = false },
            .diagrams = b.opts.diagrams,
            .highlight = b.opts.highlight,
        });
        // no renderer: the diagrams stay code (a book has no scripts to draw them)
        if (d.has_diagrams and b.opts.diagrams == null) _ = try core.renderDiagrams(&w.out, d, null);

        // the title page
        const title_body = try capture(&w, b.opts.title_page);
        // the body: sections, then the notes and references
        try w.body();
        const body = try xhtml.fromHtml(a, w.out.buf.items);
        w.out.buf.clearRetainingCapacity();

        var chapters: std.ArrayList(Chapter) = .empty;
        const title = std.mem.trim(u8, d.str("title"), " ");
        try chapters.append(a, .{ .file = "title.xhtml", .title = if (title.len > 0) try plain(a, title) else "Title", .body = try xhtml.fromHtml(a, title_body) });
        try split(a, body, &chapters);
        for (chapters.items) |*ch| try collectIds(a, ch);
        for (chapters.items) |*ch| ch.body = try marks(a, try relink(a, ch.body, ch.file, chapters.items));

        // the contents: the resolved headings, each pointing into its file
        const nav = try navEntries(&w, chapters.items);
        const out = try b.package(d, chapters.items, nav);
        for (w.out.warnings.items) |x| try b.warnings.append(a, x);
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(a, d.warnings.items);
        try all.appendSlice(a, b.warnings.items);
        return .{ .bytes = out, .warnings = all.items };
    }

    // ------------------------------------------------------------ resources

    fn addResource(b: *Book, stem: []const u8, ext: []const u8, data: []const u8) ![]const u8 {
        const n = b.resources.items.len + 1;
        const path = try std.fmt.allocPrint(b.a, "images/{s}-{d}.{s}", .{ stem, n, ext });
        try b.resources.append(b.a, .{ .path = path, .media = mediaType(ext), .data = data, .id = try std.fmt.allocPrint(b.a, "r{d}", .{n}) });
        return path;
    }

    fn resolve(ctx: ?*anyopaque, kind: core.UrlKind, dest: []const u8) anyerror!core.Resolved {
        const b: *Book = @ptrCast(@alignCast(ctx.?));
        if (kind == .link) return .{ .url = dest };
        if (b.images.get(dest)) |p| return .{ .url = p };
        const remote = std.mem.indexOf(u8, dest, "://") != null;
        const ext = extOf(dest);
        const data: ?[]const u8 = if (remote or mediaType(ext).len == 0) null else if (b.opts.files) |f| try f.read(f.ctx, dest) else null;
        if (data) |bytes| {
            const lower = try std.ascii.allocLowerString(b.a, ext);
            const p = try b.addResource("img", if (std.mem.eql(u8, lower, "jpeg")) "jpg" else lower, if (std.mem.eql(u8, lower, "svg")) try core.svgFix(b.a, bytes) else bytes);
            try b.images.put(b.a, dest, p);
            return .{ .url = p };
        }
        try b.warnings.append(b.a, try std.fmt.allocPrint(b.a, "image {s}: {s}; a placeholder in its place", .{ dest, if (remote) "remote (a book carries its images)" else if (mediaType(ext).len == 0) "a format EPUB doesn't take" else "not found" }));
        if (b.missing == null) b.missing = try b.addResource("missing", "svg", missing_svg);
        return .{ .url = b.missing.? };
    }

    /// ```` ```{=svg} ```` → an SVG file shown with `<img>`, sized by its viewBox.
    fn svgBlock(ctx: ?*anyopaque, w: *Writer, i: u32) anyerror!bool {
        const b: *Book = @ptrCast(@alignCast(ctx.?));
        if (w.doc.nodes[i].kind != .code_block) return false;
        if (w.diagrams.get(i)) |drawn| {
            // a drawn diagram: an SVG file at its own size (up to the line's), in its figure
            const svg = try core.svgStyle(b.a, try sizedSvg(b.a, try core.svgFix(b.a, std.mem.trim(u8, drawn.svg, " \n"))), b.opts.svg_css);
            const p = try b.addResource("diagram", "svg", svg);
            var s = try w.attrsOf(&w.doc.diagramAttrs(i));
            s.extra.clearRetainingCapacity();
            const inf = w.doc.info[i];
            try w.cr();
            try w.open("figure", &s, &.{"diagram"}, if (inf.id.len > 0) inf.id else s.id);
            try w.print("\n<img class=\"diagram\" src=\"{s}\" alt=\"\">\n", .{p});
            try w.figcaption(i);
            try w.raw("</figure>\n");
            return true;
        }
        const fmt = html.rawFormat(std.mem.trim(u8, w.doc.aux(i), " \t")) orelse return false;
        if (!std.mem.eql(u8, fmt, "svg")) return false;
        const svg = try core.svgStyle(b.a, try sizedSvg(b.a, try core.svgFix(b.a, std.mem.trim(u8, try w.codeText(i), " \n"))), b.opts.svg_css);
        const p = try b.addResource("figure", "svg", svg);
        try w.cr();
        try w.print("<img class=\"svg\" src=\"{s}\" alt=\"\">\n", .{p});
        return true;
    }

    // -------------------------------------------------------------- package

    fn package(b: *Book, d: *const Doc, chapters: []const Chapter, nav: []const NavEntry) ![]const u8 {
        const a = b.a;
        var z: zip.Writer = .{ .a = a };
        try z.add("mimetype", "application/epub+zip", .{ .store = true });
        try z.add("META-INF/container.xml",
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            \\<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            \\</container>
            \\
        , .{});
        const title = std.mem.trim(u8, d.str("title"), " ");
        const book_title = if (title.len > 0) try plain(a, title) else "Untitled";
        const uid = try uuid(a, d.src);

        for (chapters) |ch| try z.add(try std.fmt.allocPrint(a, "OEBPS/{s}", .{ch.file}), try b.page(ch.title, ch.body), .{});
        try z.add("OEBPS/nav.xhtml", try b.navDoc(book_title, nav), .{});
        try z.add("OEBPS/toc.ncx", try ncx(a, uid, book_title, nav), .{});
        try z.add("OEBPS/style.css", b.opts.css, .{});
        for (b.resources.items) |r| try z.add(try std.fmt.allocPrint(a, "OEBPS/{s}", .{r.path}), r.data, .{});
        for (b.opts.fonts) |f| try z.add(try std.fmt.allocPrint(a, "OEBPS/{s}", .{f.path}), f.data, .{});

        // the package document
        var o: std.ArrayList(u8) = .empty;
        try o.print(a,
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid" xml:lang="{s}">
            \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            \\<dc:identifier id="uid">urn:uuid:{s}</dc:identifier>
            \\<dc:title>
        , .{ b.opts.lang, uid });
        try escXml(a, &o, book_title);
        try o.print(a, "</dc:title>\n<dc:language>{s}</dc:language>\n", .{b.opts.lang});
        for (try core.strings(a, d.meta.get("author"))) |au| {
            try o.appendSlice(a, "<dc:creator>");
            try escXml(a, &o, try plain(a, au));
            try o.appendSlice(a, "</dc:creator>\n");
        }
        if (d.str("subtitle").len > 0 or d.str("description").len > 0) {
            try o.appendSlice(a, "<dc:description>");
            try escXml(a, &o, try plain(a, if (d.str("description").len > 0) d.str("description") else d.str("subtitle")));
            try o.appendSlice(a, "</dc:description>\n");
        }
        const date = std.mem.trim(u8, d.str("date"), " ");
        const dated = date.len >= 10 and date[4] == '-' and date[7] == '-';
        if (dated) try o.print(a, "<dc:date>{s}</dc:date>\n", .{date[0..10]});
        const modified = if (b.opts.modified.len > 0) b.opts.modified else if (dated) try std.fmt.allocPrint(a, "{s}T00:00:00Z", .{date[0..10]}) else "2000-01-01T00:00:00Z";
        try o.print(a, "<meta property=\"dcterms:modified\">{s}</meta>\n<meta name=\"generator\" content=\"zmd\"/>\n</metadata>\n<manifest>\n", .{modified});
        try o.appendSlice(a, "<item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>\n");
        try o.appendSlice(a, "<item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>\n");
        try o.appendSlice(a, "<item id=\"css\" href=\"style.css\" media-type=\"text/css\"/>\n");
        for (chapters, 0..) |ch, k| {
            try o.print(a, "<item id=\"c{d}\" href=\"{s}\" media-type=\"application/xhtml+xml\"", .{ k, ch.file });
            const math = std.mem.indexOf(u8, ch.body, "<math") != null;
            const svg = std.mem.indexOf(u8, ch.body, "<svg") != null;
            if (math or svg) try o.print(a, " properties=\"{s}{s}{s}\"", .{ if (math) "mathml" else "", if (math and svg) " " else "", if (svg) "svg" else "" });
            try o.appendSlice(a, "/>\n");
        }
        for (b.resources.items) |r| try o.print(a, "<item id=\"{s}\" href=\"{s}\" media-type=\"{s}\"/>\n", .{ r.id, r.path, r.media });
        for (b.opts.fonts, 0..) |f, k| try o.print(a, "<item id=\"f{d}\" href=\"{s}\" media-type=\"{s}\"/>\n", .{ k, f.path, mediaType(extOf(f.path)) });
        try o.appendSlice(a, "</manifest>\n<spine toc=\"ncx\">\n");
        for (chapters, 0..) |_, k| try o.print(a, "<itemref idref=\"c{d}\"/>\n", .{k});
        try o.appendSlice(a, "</spine>\n</package>\n");
        try z.add("OEBPS/content.opf", o.items, .{});
        return z.finish();
    }

    fn page(b: *Book, title: []const u8, body: []const u8) ![]const u8 {
        const a = b.a;
        var o: std.ArrayList(u8) = .empty;
        try o.print(a,
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE html>
            \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="{s}" xml:lang="{s}">
            \\<head>
            \\<meta charset="UTF-8"/>
            \\<title>
        , .{ b.opts.lang, b.opts.lang });
        try escXml(a, &o, title);
        try o.appendSlice(a, "</title>\n<link rel=\"stylesheet\" type=\"text/css\" href=\"style.css\"/>\n</head>\n<body");
        if (b.opts.body_class.len > 0) try o.print(a, " class=\"{s}\"", .{b.opts.body_class});
        try o.appendSlice(a, ">\n");
        try o.appendSlice(a, body);
        try o.appendSlice(a, "\n</body>\n</html>\n");
        return o.items;
    }

    /// The navigation document: the contents as nested lists, and landmarks.
    fn navDoc(b: *Book, title: []const u8, nav: []const NavEntry) ![]const u8 {
        const a = b.a;
        var o: std.ArrayList(u8) = .empty;
        try o.appendSlice(a, "<nav epub:type=\"toc\" id=\"toc\">\n<h1>Contents</h1>\n");
        try navList(a, &o, nav);
        try o.appendSlice(a, "</nav>\n<nav epub:type=\"landmarks\" hidden=\"hidden\">\n<ol>\n<li><a epub:type=\"titlepage\" href=\"title.xhtml\">Title page</a></li>\n");
        try o.appendSlice(a, "<li><a epub:type=\"toc\" href=\"nav.xhtml\">Contents</a></li>\n");
        if (nav.len > 0) try o.print(a, "<li><a epub:type=\"bodymatter\" href=\"{s}\">Start</a></li>\n", .{nav[0].href});
        try o.appendSlice(a, "</ol>\n</nav>\n");
        return b.page(title, o.items);
    }
};

// ------------------------------------------------------------------ math

const MathCtx = struct {
    fn run(_: *anyopaque, a: Allocator, items: []const core.MathItem) anyerror![]const []const u8 {
        const out = try a.alloc([]const u8, items.len);
        for (items, 0..) |it, k| out[k] = try texmath.toMathml(a, it.tex, it.display);
        return out;
    }
};

// -------------------------------------------------------------- chapters

/// What the title page writes, as HTML.
fn capture(w: *Writer, tp: ?TitlePage) ![]const u8 {
    if (tp) |t| try t.write(t.ctx, w) else try w.titleBlock();
    const got = try w.a.dupe(u8, w.out.buf.items);
    w.out.buf.clearRetainingCapacity();
    return got;
}

/// A file per top-level `<section>`; anything before the first (an
/// abstract) is a section of its own.
fn split(a: Allocator, body: []const u8, chapters: *std.ArrayList(Chapter)) !void {
    var k: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, k, '<')) |lt| {
        k = lt + 1;
        if (std.mem.startsWith(u8, body[lt..], "<section") and (body[lt + 8] == ' ' or body[lt + 8] == '>')) {
            if (depth == 0 and lt > start) try addChapter(a, chapters, body[start..lt]);
            if (depth == 0) start = lt;
            depth += 1;
        } else if (std.mem.startsWith(u8, body[lt..], "</section>")) {
            if (depth > 0) depth -= 1;
            if (depth == 0) {
                try addChapter(a, chapters, body[start .. lt + 10]);
                start = lt + 10;
            }
        }
    }
    if (start < body.len) try addChapter(a, chapters, body[start..]);
}

fn addChapter(a: Allocator, chapters: *std.ArrayList(Chapter), part: []const u8) !void {
    const t = std.mem.trim(u8, part, " \n\t");
    if (t.len == 0) return;
    // its title: the first heading's text
    var title: []const u8 = "";
    for ([_][]const u8{ "<h1", "<h2", "<h3" }) |h| if (title.len == 0) if (std.mem.indexOf(u8, t, h)) |at| {
        const gt = std.mem.indexOfScalarPos(u8, t, at, '>') orelse continue;
        const end = std.mem.indexOf(u8, t[gt..], "</h") orelse continue;
        title = try stripTags(a, t[gt + 1 .. gt + end]);
    };
    if (title.len == 0) title = if (std.mem.indexOf(u8, t, "class=\"abstract") != null) "Abstract" else "Introduction";
    const n = chapters.items.len;
    try chapters.append(a, .{ .file = try std.fmt.allocPrint(a, "s{d:0>2}.xhtml", .{n}), .title = title, .body = t });
}

fn collectIds(a: Allocator, ch: *Chapter) !void {
    var k: usize = 0;
    while (std.mem.indexOfPos(u8, ch.body, k, " id=\"")) |at| {
        const v = at + 5;
        const end = std.mem.indexOfScalarPos(u8, ch.body, v, '"') orelse break;
        try ch.ids.put(a, ch.body[v..end], {});
        k = end;
    }
}

fn fileOf(chapters: []const Chapter, id: []const u8) ?[]const u8 {
    for (chapters) |ch| if (ch.ids.contains(id)) return ch.file;
    return null;
}

/// `href="#x"` → `href="sNN.xhtml#x"` where `x` is in another file.
fn relink(a: Allocator, body: []const u8, here: []const u8, chapters: []const Chapter) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (std.mem.indexOfPos(u8, body, k, "href=\"#")) |at| {
        const v = at + 7;
        const end = std.mem.indexOfScalarPos(u8, body, v, '"') orelse break;
        try o.appendSlice(a, body[k .. v - 1]);
        const id = body[v..end];
        if (fileOf(chapters, id)) |f| if (!std.mem.eql(u8, f, here)) try o.appendSlice(a, f);
        try o.append(a, '#');
        try o.appendSlice(a, id);
        k = end;
    }
    try o.appendSlice(a, body[k..]);
    return o.items;
}

/// Footnote references and notes marked for pop-ups.
fn marks(a: Allocator, body: []const u8) ![]const u8 {
    const s1 = try std.mem.replaceOwned(u8, a, body, "<sup class=\"fnref\"><a ", "<sup class=\"fnref\"><a epub:type=\"noteref\" ");
    var o: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (std.mem.indexOfPos(u8, s1, k, "<li id=\"fn-")) |at| {
        try o.appendSlice(a, s1[k .. at + 3]);
        try o.appendSlice(a, " epub:type=\"footnote\"");
        k = at + 3;
    }
    try o.appendSlice(a, s1[k..]);
    return o.items;
}

// ------------------------------------------------------------- the contents

const NavEntry = struct { level: u8, label: []const u8, href: []const u8 };

fn navEntries(w: *Writer, chapters: []const Chapter) ![]const NavEntry {
    const a = w.a;
    var out: std.ArrayList(NavEntry) = .empty;
    for (w.doc.toc.items) |e| {
        if (e.id.len == 0) continue;
        const f = fileOf(chapters, e.id) orelse continue;
        const level: u8 = switch (e.kind) {
            .part, .entry => 1,
            .sub => 2,
            .sub2 => 3,
        };
        var label: std.ArrayList(u8) = .empty;
        if (e.num.len > 0 and !std.mem.eql(u8, e.num, "—")) {
            try label.appendSlice(a, e.num);
            try label.append(a, ' ');
        }
        try label.appendSlice(a, try plainFragment(w, e.text));
        try out.append(a, .{ .level = level, .label = label.items, .href = try std.fmt.allocPrint(a, "{s}#{s}", .{ f, e.id }) });
    }
    // notes and references, after the sections
    for (chapters) |ch| for ([_][2][]const u8{ .{ "notes", "Notes" }, .{ "refs", "References" } }) |x| if (ch.ids.contains(x[0]) and !listed(out.items, x[0])) {
        try out.append(a, .{ .level = 1, .label = x[1], .href = try std.fmt.allocPrint(a, "{s}#{s}", .{ ch.file, x[0] }) });
    };
    return out.items;
}

fn listed(nav: []const NavEntry, id: []const u8) bool {
    for (nav) |e| if (std.mem.endsWith(u8, e.href, id) and e.href[e.href.len - id.len - 1] == '#') return true;
    return false;
}

fn navList(a: Allocator, o: *std.ArrayList(u8), nav: []const NavEntry) !void {
    try o.appendSlice(a, "<ol>\n");
    var level: u8 = 1;
    for (nav, 0..) |e, k| {
        const lv = @max(1, @min(e.level, level + 1)); // never skip a level
        if (k > 0) {
            if (lv > level) try o.appendSlice(a, "\n<ol>\n") else {
                try o.appendSlice(a, "</li>\n");
                var l = level;
                while (l > lv) : (l -= 1) try o.appendSlice(a, "</ol>\n</li>\n");
            }
        }
        level = lv;
        try o.print(a, "<li><a href=\"{s}\">", .{e.href});
        try escXml(a, o, e.label);
        try o.appendSlice(a, "</a>");
    }
    if (nav.len > 0) {
        try o.appendSlice(a, "</li>\n");
        var l = level;
        while (l > 1) : (l -= 1) try o.appendSlice(a, "</ol>\n</li>\n");
    }
    try o.appendSlice(a, "</ol>\n");
}

fn ncx(a: Allocator, uid: []const u8, title: []const u8, nav: []const NavEntry) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
        \\<head><meta name="dtb:uid" content="urn:uuid:{s}"/><meta name="dtb:depth" content="3"/></head>
        \\<docTitle><text>
    , .{uid});
    try escXml(a, &o, title);
    try o.appendSlice(a, "</text></docTitle>\n<navMap>\n");
    var open: u8 = 0;
    for (nav, 0..) |e, k| {
        const lv = @max(1, @min(e.level, open + 1));
        while (open >= lv) : (open -= 1) try o.appendSlice(a, "</navPoint>\n");
        try o.print(a, "<navPoint id=\"n{d}\" playOrder=\"{d}\"><navLabel><text>", .{ k + 1, k + 1 });
        try escXml(a, &o, e.label);
        try o.print(a, "</text></navLabel><content src=\"{s}\"/>\n", .{e.href});
        open = lv;
    }
    while (open > 0) : (open -= 1) try o.appendSlice(a, "</navPoint>\n");
    try o.appendSlice(a, "</navMap>\n</ncx>\n");
    return o.items;
}

// ------------------------------------------------------------------ helpers

/// Inline Markdown (a heading's source text) as plain text.
fn plainFragment(w: *Writer, text: []const u8) ![]const u8 {
    const saved = w.out.buf;
    w.out.buf = .empty;
    defer w.out.buf = saved;
    try w.fragment(text);
    return stripTags(w.a, try xhtml.fromHtml(w.a, w.out.buf.items));
}

/// Markdown-light text (a title) without its markup characters.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (s) |c| if (c != '*' and c != '_' and c != '`') try o.append(a, c);
    return std.mem.trim(u8, o.items, " ");
}

/// Text of an XHTML fragment: tags dropped, entities decoded where XML has them.
fn stripTags(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < s.len) {
        if (s[k] == '<') {
            // MathML's annotation/alttext isn't text; skip the element's tags only
            k = (std.mem.indexOfScalarPos(u8, s, k, '>') orelse s.len - 1) + 1;
            continue;
        }
        if (s[k] == '&') {
            const end = std.mem.indexOfScalarPos(u8, s, k, ';') orelse s.len - 1;
            const ent = s[k + 1 .. end];
            if (std.mem.eql(u8, ent, "amp")) try o.append(a, '&') else if (std.mem.eql(u8, ent, "lt")) try o.append(a, '<') else if (std.mem.eql(u8, ent, "gt")) try o.append(a, '>') else if (std.mem.eql(u8, ent, "quot")) try o.append(a, '"') else if (ent.len > 1 and ent[0] == '#') {
                const cp = std.fmt.parseInt(u21, ent[1..], 10) catch 0x20;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try o.appendSlice(a, buf[0..n]);
            }
            k = end + 1;
            continue;
        }
        try o.append(a, s[k]);
        k += 1;
    }
    return std.mem.trim(u8, std.mem.collapseRepeats(u8, o.items, ' '), " \n");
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

fn extOf(path: []const u8) []const u8 {
    const q = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
    const p = path[0..q];
    const dot = std.mem.lastIndexOfScalar(u8, p, '.') orelse return "";
    return p[dot + 1 ..];
}

/// EPUB's core media types by extension; "" for one it doesn't take.
pub fn mediaType(ext: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "png", "image/png" },    .{ "jpg", "image/jpeg" },    .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },    .{ "svg", "image/svg+xml" }, .{ "webp", "image/webp" },
        .{ "ttf", "font/ttf" },     .{ "otf", "font/otf" },      .{ "woff", "font/woff" },
        .{ "woff2", "font/woff2" },
    };
    for (table) |t| if (std.ascii.eqlIgnoreCase(t[0], ext)) return t[1];
    return "";
}

/// A width and height from the viewBox, if the SVG has neither: an `<img>`
/// of it then has a size and an aspect ratio everywhere.
fn sizedSvg(a: Allocator, svg: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, svg, "<svg") orelse return svg;
    const gt = std.mem.indexOfScalarPos(u8, svg, at, '>') orelse return svg;
    const tag = svg[at..gt];
    if (std.mem.indexOf(u8, tag, " width=") != null) return svg;
    const vb = std.mem.indexOf(u8, tag, "viewBox=\"") orelse return svg;
    const v = tag[vb + 9 ..];
    const end = std.mem.indexOfScalar(u8, v, '"') orelse return svg;
    var it = std.mem.tokenizeAny(u8, v[0..end], " ,");
    var nums: [4][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) if (n < 4) {
        nums[n] = x;
    };
    if (n != 4) return svg;
    return std.fmt.allocPrint(a, "{s} width=\"{s}\" height=\"{s}\"{s}", .{ svg[0 .. at + 4], nums[2], nums[3], svg[at + 4 ..] });
}

/// A stable identifier from the source: the same document, the same book.
fn uuid(a: Allocator, src: []const u8) ![]const u8 {
    var h: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(src, &h, .{});
    h[6] = (h[6] & 0x0f) | 0x30; // a name-based UUID
    h[8] = (h[8] & 0x3f) | 0x80;
    const x = std.fmt.bytesToHex(h, .lower);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ x[0..8], x[8..12], x[12..16], x[16..20], x[20..32] });
}

const missing_svg =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="400" height="120" viewBox="0 0 400 120"><rect x="1" y="1" width="398" height="118" fill="none" stroke="#999" stroke-dasharray="6 4"/><text x="200" y="66" text-anchor="middle" font-family="sans-serif" font-size="16" fill="#666">Image not included</text></svg>
;

// ================================================================== tests

test "epub: chapters, contents, footnotes, math and images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\---
        \\title: A *study*
        \\author: Ann
        \\date: 2026-03-04
        \\---
        \\
        \\::: abstract
        \\In short.
        \\:::
        \\
        \\## Start {#start}
        \\
        \\Text with a note[^n] and $x^2$, see [@later].
        \\
        \\![a chart](chart.png)
        \\
        \\## Later {#later}
        \\
        \\Back to [@start].<br>
        \\
        \\```{=svg}
        \\<svg viewbox="0 0 10 5"><rect width="1" height="1"/></svg>
        \\```
        \\
        \\[^n]: The note.
        \\
    , .{});
    const Files = struct {
        fn read(_: ?*anyopaque, path: []const u8) anyerror!?[]const u8 {
            return if (std.mem.eql(u8, path, "chart.png")) "\x89PNG fake" else null;
        }
    };
    const out = try render(a, &d, .{ .files = .{ .read = Files.read } });
    const bytes = out.bytes;
    try std.testing.expectEqualStrings("mimetype", bytes[30..38]);

    // read every entry back (deflated ones inflated)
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
    const opf = entries.get("OEBPS/content.opf").?;
    for ([_][]const u8{ "<dc:title>A study</dc:title>", "<dc:creator>Ann</dc:creator>", "2026-03-04T00:00:00Z", "properties=\"mathml\"", "image/png", "image/svg+xml", "properties=\"nav\"" }) |want|
        if (std.mem.indexOf(u8, opf, want) == null) {
            std.debug.print("opf missing {s}\n{s}\n", .{ want, opf });
            return error.TestUnexpectedResult;
        };
    const nav = entries.get("OEBPS/nav.xhtml").?;
    for ([_][]const u8{ "s01.xhtml#abstract\">Abstract", "s02.xhtml#start\">01 Start</a>", "#notes\">Notes" }) |want|
        if (std.mem.indexOf(u8, nav, want) == null) {
            std.debug.print("nav missing {s}\n{s}\n", .{ want, nav });
            return error.TestUnexpectedResult;
        };
    const s2 = entries.get("OEBPS/s02.xhtml").?;
    for ([_][]const u8{ "<math", "epub:type=\"noteref\"", "href=\"s03.xhtml#later\"", "src=\"images/img-1.png\"" }) |want|
        if (std.mem.indexOf(u8, s2, want) == null) {
            std.debug.print("s02 missing {s}\n{s}\n", .{ want, s2 });
            return error.TestUnexpectedResult;
        };
    const s3 = entries.get("OEBPS/s03.xhtml").?;
    try std.testing.expect(std.mem.indexOf(u8, s3, "<br/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, s3, "<img class=\"svg\" src=\"images/figure-2.svg\" alt=\"\"/>") != null);
    const svg = entries.get("OEBPS/images/figure-2.svg").?;
    try std.testing.expect(std.mem.indexOf(u8, svg, " width=\"10\" height=\"5\"") != null and std.mem.indexOf(u8, svg, "xmlns=") != null);
}

test "epub: a drawn diagram is an SVG file in its figure; without a renderer, code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "---\ntitle: T\n---\n\n## One\n\n```mermaid {.wide}\ngraph LR\n```\n\n: The flow.\n", .{});
    const Fake = struct {
        fn run(_: *anyopaque, ar: Allocator, items: []const core.DiagramItem) anyerror![]const ?core.Drawn {
            const out = try ar.alloc(?core.Drawn, items.len);
            for (out) |*o| o.* = .{ .svg = "<svg width=\"96\" height=\"48\"><text>A</text></svg>" };
            return out;
        }
    };
    var ctx: u8 = 0;
    const out = try render(a, &d, .{ .diagrams = .{ .ctx = &ctx, .renderFn = Fake.run } });
    const parts = try @import("docx.zig").unzipForTest(a, out.bytes);
    var it = parts.iterator();
    var body: []const u8 = "";
    var svg = false;
    while (it.next()) |e| {
        if (std.mem.indexOf(u8, e.key_ptr.*, "diagram") != null and std.mem.endsWith(u8, e.key_ptr.*, ".svg")) svg = true;
        if (std.mem.indexOf(u8, e.value_ptr.*, "<figure class=\"diagram wide\" id=\"fig1\">") != null) body = e.value_ptr.*;
    }
    try std.testing.expect(svg);
    try std.testing.expect(std.mem.indexOf(u8, body, "<img class=\"diagram\" src=\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Figure 1.</span> The flow.</figcaption>") != null);
    const bare = try render(a, &d, .{});
    try std.testing.expect(std.mem.indexOf(u8, bare.warnings[bare.warnings.len - 1], "left as code: no diagram renderer") != null);
}
