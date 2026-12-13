//! What every exporter shares: the output buffer and warnings, URL
//! resolution, math pre-rendering, and the extension mechanism.
//!
//! An exporter is a `Writer` over a resolved `Doc` with two entry points
//! per node class, `block(i)` and `inlineNode(i)`. Both first offer the
//! node to the writer's extensions, then fall back to the format's vanilla
//! rendering (`defaultBlock` / `defaultInline`). An extension is how a
//! style layer flavors an export without forking it:
//!
//!   const Card = struct {
//!       fn render(_: ?*anyopaque, w: *html.Writer, i: u32) !void {
//!           try w.raw("<div class=\"card\">");
//!           try w.blocks(i);            // children go through extensions too
//!           try w.raw("</div>\n");
//!       }
//!   };
//!   const flavor: html.Extension = .{ .containers = &.{.{ .name = "card", .render = Card.render }} };
//!   const out = try html.render(arena, &doc, .{ .extensions = &.{flavor} });
//!
//! Extensions are consulted in order; the first that handles a node wins.
//! Inside an override, `w.defaultBlock(i)` renders the node the vanilla
//! way (wrap it, decorate it), and `w.blocks(i)` / `w.inlines(i)` render
//! its children through the extensions again.

const std = @import("std");
const doc_mod = @import("../doc/root.zig");
const node = @import("../node.zig");
const scan = @import("../syntax/scan.zig");
const yaml = @import("../yaml.zig");

const Doc = doc_mod.Doc;
const Allocator = std.mem.Allocator;

/// What a destination is for, so a resolver can treat images differently.
pub const UrlKind = enum { link, image };

/// A rewritten destination; width/height (0 = unknown) are an image's
/// intrinsic size in pixels, if the resolver read it.
pub const Resolved = struct { url: []const u8, width: u32 = 0, height: u32 = 0 };

/// Rewrites a link or image destination as written in the source (a site
/// maps paths relative to the page's file to its output layout, collects
/// the files it must publish, reads image sizes). Called once per link or
/// image, in document order, with backslash escapes resolved.
pub const UrlResolver = struct {
    ctx: ?*anyopaque = null,
    resolve: *const fn (ctx: ?*anyopaque, kind: UrlKind, dest: []const u8) anyerror!Resolved,
};

/// Reads a file the document names (an image's path as written, relative
/// to the document), for formats that carry their files (EPUB, DOCX).
/// Null: there is no such file.
pub const FileReader = struct {
    ctx: ?*anyopaque = null,
    read: *const fn (ctx: ?*anyopaque, path: []const u8) anyerror!?[]const u8,
};

/// Turns a raw block meant for another format (```` ```{=svg} ````, an HTML
/// block) into a file the exporter can include — an SVG diagram as a PDF
/// for LaTeX. Returns the file's path, or null to leave the block out.
pub const RawConverter = struct {
    ctx: ?*anyopaque = null,
    convert: *const fn (ctx: ?*anyopaque, format: []const u8, text: []const u8) anyerror!?[]const u8,
};

/// The result of an export: the bytes and what went wrong along the way
/// (the document's own warnings first).
pub const Output = struct { bytes: []const u8, warnings: []const []const u8 };

/// An extension to the exporter whose writer is `W`. Every field is
/// optional; set only the hooks you need.
pub fn Extension(comptime W: type) type {
    return struct {
        const Self = @This();

        /// Passed back to every hook: the extension's own state.
        ctx: ?*anyopaque = null,
        /// `::: name` containers this extension renders: a component is a
        /// name and a render function.
        containers: []const Container = &.{},
        /// Any block node. Return true when handled, false to pass it on.
        block: ?*const fn (ctx: ?*anyopaque, w: *W, i: u32) anyerror!bool = null,
        /// Any inline node. Return true when handled, false to pass it on.
        @"inline": ?*const fn (ctx: ?*anyopaque, w: *W, i: u32) anyerror!bool = null,
        /// The whole document: the frame around the body (a page's head and
        /// chrome, a LaTeX preamble). Return true when written.
        document: ?*const fn (ctx: ?*anyopaque, w: *W) anyerror!bool = null,

        pub const Container = struct {
            name: []const u8,
            render: *const fn (ctx: ?*anyopaque, w: *W, i: u32) anyerror!void,
        };

        /// Offer block `i` to the extensions; true if one rendered it.
        pub fn dispatchBlock(exts: []const Self, w: *W, i: u32) !bool {
            const is_div = w.doc.nodes[i].kind == .div;
            const name = if (is_div) w.doc.divName(i) else "";
            for (exts) |e| {
                if (is_div) for (e.containers) |c| if (std.mem.eql(u8, c.name, name)) {
                    try c.render(e.ctx, w, i);
                    return true;
                };
                if (e.block) |f| if (try f(e.ctx, w, i)) return true;
            }
            return false;
        }

        pub fn dispatchInline(exts: []const Self, w: *W, i: u32) !bool {
            for (exts) |e| if (e.@"inline") |f| if (try f(e.ctx, w, i)) return true;
            return false;
        }

        pub fn dispatchDocument(exts: []const Self, w: *W) !bool {
            for (exts) |e| if (e.document) |f| if (try f(e.ctx, w)) return true;
            return false;
        }
    };
}

/// The output buffer and warnings every writer embeds as `out`.
pub const Sink = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,

    pub fn raw(s: *Sink, bytes: []const u8) !void {
        try s.buf.appendSlice(s.a, bytes);
    }

    pub fn byte(s: *Sink, c: u8) !void {
        try s.buf.append(s.a, c);
    }

    pub fn print(s: *Sink, comptime fmt: []const u8, args: anytype) !void {
        try s.buf.print(s.a, fmt, args);
    }

    /// A newline unless the output is empty or already ends with one.
    pub fn cr(s: *Sink) !void {
        const items = s.buf.items;
        if (items.len > 0 and items[items.len - 1] != '\n') try s.buf.append(s.a, '\n');
    }

    pub fn warn(s: *Sink, comptime fmt: []const u8, args: anytype) !void {
        try s.warnings.append(s.a, try std.fmt.allocPrint(s.a, fmt, args));
    }

    /// The document's warnings, then this export's.
    pub fn output(s: *Sink, d: *const Doc) !Output {
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(s.a, d.warnings.items);
        try all.appendSlice(s.a, s.warnings.items);
        return .{ .bytes = s.buf.items, .warnings = all.items };
    }
};

/// A destination as the resolver sees it: backslash escapes resolved.
pub fn unescapeDest(a: Allocator, d: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, d, '\\') == null) return d;
    var plain: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < d.len) : (k += 1) {
        if (d[k] == '\\' and k + 1 < d.len and scan.isPunct(d[k + 1])) k += 1;
        try plain.append(a, d[k]);
    }
    return plain.items;
}

/// Run `resolver` (if any) on a destination as written in the source.
pub fn resolveUrl(a: Allocator, resolver: ?UrlResolver, kind: UrlKind, dest: []const u8) !Resolved {
    const r = resolver orelse return .{ .url = dest };
    return r.resolve(r.ctx, kind, try unescapeDest(a, dest));
}

/// Render inline Markdown from a metadata string (title, byline, a tile)
/// with writer `w`: the fragment shares the document's labels, so
/// cross-references in it resolve. `w` needs `doc` and `inlines`.
pub fn fragment(w: anytype, text: []const u8) !void {
    if (text.len == 0) return;
    const fd = try w.doc.fragment(text);
    const saved = w.doc;
    w.doc = &fd;
    defer w.doc = saved;
    var c = w.doc.child(0);
    var first = true;
    while (c) |x| : (c = w.doc.next(x)) {
        if (w.doc.nodes[x].kind != .paragraph) continue;
        if (!first) try w.out.byte(' ');
        first = false;
        try w.inlines(x);
    }
}

/// A metadata field that is a string or a list of strings (`author: Ann`,
/// `author: [Ann, Bo]`), as a list.
pub fn strings(a: Allocator, v: ?yaml.Value) ![]const []const u8 {
    const x = v orelse return &.{};
    if (x == .str) return a.dupe([]const u8, &.{x.str});
    var out: std.ArrayList([]const u8) = .empty;
    for (yaml.Value.items(x)) |item| if (item == .str) try out.append(a, item.str);
    return out.items;
}

/// SVG as an HTML parser leaves it (lowercased `viewbox`, no namespace) made
/// valid XML again for an SVG renderer: the namespace added, the camel-cased
/// attribute and element names restored.
pub fn svgFix(a: Allocator, s: []const u8) ![]const u8 {
    const names = [_][]const u8{
        "viewBox",          "preserveAspectRatio", "refX",          "refY",              "markerWidth",
        "markerHeight",     "markerUnits",         "gradientUnits", "gradientTransform", "patternUnits",
        "patternTransform", "patternContentUnits", "stdDeviation",  "textLength",        "lengthAdjust",
        "startOffset",      "clipPathUnits",       "maskUnits",     "maskContentUnits",  "spreadMethod",
        "baseFrequency",    "numOctaves",          "kernelMatrix",  "tableValues",       "pathLength",
        "linearGradient",   "radialGradient",      "clipPath",      "textPath",          "foreignObject",
        "feGaussianBlur",   "feOffset",            "feBlend",       "feColorMatrix",     "feMerge",
        "feMergeNode",      "feFlood",             "feComposite",   "feDropShadow",
    };
    var out: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < s.len) {
        // attribute or element names follow a space, `<` or `</`
        const boundary = k == 0 or s[k - 1] == ' ' or s[k - 1] == '<' or s[k - 1] == '/' or s[k - 1] == '\n' or s[k - 1] == '\t';
        if (boundary) {
            const hit = for (names) |n| {
                if (k + n.len <= s.len and std.ascii.eqlIgnoreCase(s[k..][0..n.len], n) and
                    (k + n.len == s.len or std.mem.indexOfScalar(u8, "= >/\n\t", s[k + n.len]) != null)) break n;
            } else null;
            if (hit) |n| {
                try out.appendSlice(a, n);
                k += n.len;
                continue;
            }
        }
        try out.append(a, s[k]);
        k += 1;
    }
    var svg = out.items;
    if (std.mem.indexOf(u8, svg, "xmlns=") == null) if (std.mem.indexOf(u8, svg, "<svg")) |at| {
        svg = try std.mem.concat(a, u8, &.{ svg[0 .. at + 4], " xmlns=\"http://www.w3.org/2000/svg\"", svg[at + 4 ..] });
    };
    return svg;
}

/// `css` as a `<style>` first inside the SVG's root (a figure's text in the
/// document's faces); the SVG as is when `css` is empty.
pub fn svgStyle(a: Allocator, svg: []const u8, css: []const u8) ![]const u8 {
    if (css.len == 0) return svg;
    const at = std.mem.indexOf(u8, svg, "<svg") orelse return svg;
    const gt = std.mem.indexOfScalarPos(u8, svg, at, '>') orelse return svg;
    if (svg[gt - 1] == '/') return svg;
    return std.mem.concat(a, u8, &.{ svg[0 .. gt + 1], "<style>", css, "</style>", svg[gt + 1 ..] });
}

// -------------------------------------------------------------- diagrams

/// A diagram's language (`mermaid`) and source.
pub const DiagramItem = struct { lang: []const u8, src: []const u8 };

/// A drawn diagram: a standalone SVG with its own `width` and `height`, and
/// optionally the same as a PNG (at any scale) for readers that draw no SVG
/// (a Word file's picture carries both).
pub const Drawn = struct { svg: []const u8, png: []const u8 = "" };

/// Draws a batch of diagrams for a format that can't draw them itself (a PDF,
/// a book, a Word file), one per item, or null for one that didn't draw (it
/// stays code).
pub const DiagramRenderer = struct {
    ctx: *anyopaque,
    renderFn: *const fn (ctx: *anyopaque, arena: Allocator, items: []const DiagramItem) anyerror![]const ?Drawn,
};

/// Drawn diagrams by node index.
pub const DiagramMap = std.AutoHashMapUnmanaged(u32, Drawn);

/// Draw every diagram of `d` in one batch. Failures become warnings (the
/// diagram is then left as code), as does having diagrams and no renderer.
pub fn renderDiagrams(s: *Sink, d: *const Doc, renderer: ?DiagramRenderer) !DiagramMap {
    var map: DiagramMap = .empty;
    if (!d.has_diagrams) return map;
    var idx: std.ArrayList(u32) = .empty;
    var items: std.ArrayList(DiagramItem) = .empty;
    for (d.nodes, 0..) |_, k| {
        const i: u32 = @intCast(k);
        if (!d.isDiagram(i)) continue;
        try idx.append(s.a, i);
        try items.append(s.a, .{ .lang = d.codeLang(i), .src = try d.codeText(i) });
    }
    const r = renderer orelse {
        try s.warn("{d} diagram(s) left as code: no diagram renderer", .{items.items.len});
        return map;
    };
    const out = r.renderFn(r.ctx, s.a, items.items) catch |e| {
        try s.warn("diagrams left as code: rendering failed ({s})", .{@errorName(e)});
        return map;
    };
    if (out.len != items.items.len) {
        try s.warn("diagram renderer returned {d} results for {d} items", .{ out.len, items.items.len });
        return map;
    }
    for (idx.items, out, 1..) |i, svg, n| {
        if (svg) |x| try map.put(s.a, i, x) else try s.warn("diagram {d} didn't draw; left as code", .{n});
    }
    return map;
}

// ------------------------------------------------------------------ math

pub const MathItem = struct { tex: []const u8, display: bool };

/// Renders a batch of TeX snippets for a format that can't take TeX as is
/// (HTML: KaTeX, MathJax), one string per item.
pub const MathRenderer = struct {
    ctx: *anyopaque,
    renderFn: *const fn (ctx: *anyopaque, arena: Allocator, items: []const MathItem) anyerror![]const []const u8,
};

/// Rendered math by node index.
pub const MathMap = std.AutoHashMapUnmanaged(u32, []const u8);

/// Render every math node of `d` in one batch. Failures become warnings
/// (the math is then left as TeX); no renderer and some math is a warning.
pub fn renderMath(s: *Sink, d: *const Doc, renderer: ?MathRenderer) !MathMap {
    var map: MathMap = .empty;
    if (!d.has_math) return map;
    var idx: std.ArrayList(u32) = .empty;
    var items: std.ArrayList(MathItem) = .empty;
    for (d.nodes, 0..) |n, i| {
        if (n.kind != .math_span and n.kind != .math_block) continue;
        try idx.append(s.a, @intCast(i));
        try items.append(s.a, .{ .tex = try d.mathTex(@intCast(i)), .display = n.kind == .math_block or (n.flags & node.math_display) != 0 });
    }
    const m = renderer orelse {
        try s.warn("{d} math expression(s) left as TeX: no math renderer (pass --katex)", .{items.items.len});
        return map;
    };
    const out = m.renderFn(m.ctx, s.a, items.items) catch |e| {
        try s.warn("math rendering failed ({s}); left as TeX", .{@errorName(e)});
        return map;
    };
    if (out.len != items.items.len) {
        try s.warn("math renderer returned {d} results for {d} items", .{ out.len, items.items.len });
        return map;
    }
    for (idx.items, out) |i, h| try map.put(s.a, i, h);
    return map;
}
