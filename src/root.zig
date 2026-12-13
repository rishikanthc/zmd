//! zmd — a fast, robust Markdown parser producing a flat, source-mapped AST,
//! and exporters for the documents written in it.
//!
//! The pipeline, one directory per stage:
//!
//!   source ──Parser──▶ []Node ──doc.build──▶ Doc ──exporters.*──▶ html / latex / typst / json
//!           syntax/             doc/                exporters/
//!
//!   - `Parser` / `Document` (parser.zig): Markdown → the node array.
//!     `html` renders a raw parse as CommonMark/GFM-exact HTML (editors,
//!     the spec suite, the fuzzer).
//!   - `doc`: the resolved document — numbering, ids, contents, captions,
//!     cross-references, footnotes, citations, merged cells. Format-neutral.
//!   - `exporters`: vanilla output formats over a `Doc`. Each takes
//!     extensions, which is how a style layer (docma) flavors the output.
//!
//!   var p = zmd.Parser.init(gpa);
//!   defer p.deinit();
//!   var nodes: std.ArrayList(zmd.Node) = .empty;
//!   try p.parse(src, .gfm, &nodes);       // nodes.items[0] is the document

const std = @import("std");
const parser = @import("parser.zig");

// ---- the AST ----
pub const node = @import("node.zig");
pub const Node = node.Node;
pub const Kind = node.Kind;
pub const Options = node.Options;
pub const none = node.none;

// ---- parsing ----
pub const Parser = parser.Parser;
pub const Document = parser.Document;
pub const Error = parser.Error;
pub const toHtml = parser.toHtml;
/// Edits and what they changed: `Change`, `Shift`, `check`.
pub const incremental = @import("incremental.zig");
pub const Change = incremental.Change;
pub const validate = @import("syntax/validate.zig").validate;
/// `{#id .class key=val}` attribute blocks.
pub const attrs = @import("syntax/attrs.zig");
/// Link destinations and titles.
pub const link = @import("syntax/link.zig");

/// A raw parse → CommonMark/GFM-exact HTML (one loop, no recursion).
pub const html = @import("html.zig");

// ---- documents ----
/// YAML subset for frontmatter and series config.
pub const yaml = @import("yaml.zig");
/// The resolved document: a parse plus numbering, ids, contents, captions,
/// cross-references, notes, citations and table grids. Exporters read it.
pub const doc = @import("doc/root.zig");
pub const Doc = doc.Doc;

/// Markdown canvases: an infinite canvas stored as one Markdown file, the
/// layout in a compressed `canvas:` frontmatter key (docs/canvas.md).
pub const canvas = @import("canvas/root.zig");

/// Output formats for a resolved document. Every exporter has the same
/// shape: `render(arena, *const Doc, Options) !Output`, with extensions
/// in `Options` (see exporters/core.zig).
pub const exporters = struct {
    /// What exporters share: the extension mechanism, URL resolution, math.
    pub const core = @import("exporters/core.zig");
    pub const html = @import("exporters/html.zig");
    pub const latex = @import("exporters/latex.zig");
    pub const typst = @import("exporters/typst.zig");
    pub const json = @import("exporters/json.zig");
    /// EPUB 3 on the HTML exporter: XHTML chapters, MathML, a zip.
    pub const epub = @import("exporters/epub.zig");
    /// DOCX (WordprocessingML): styled paragraphs, Office Math, a zip.
    pub const docx = @import("exporters/docx.zig");
    /// TeX math → MathML / Office Math (OMML).
    pub const texmath = @import("exporters/texmath.zig");
    /// Interactive widgets for the HTML export: the model and the runtime.
    pub const widgets = @import("exporters/widgets.zig");
    /// HTML → well-formed XHTML.
    pub const xhtml = @import("exporters/xhtml.zig");
    /// An in-memory ZIP writer (EPUB, DOCX containers).
    pub const zip = @import("exporters/zip.zig");
    /// Syntax highlighting for fenced code: kinds of token, for the exporters to colour.
    pub const highlight = @import("exporters/highlight.zig");
};

test {
    _ = @import("syntax/scan.zig");
    _ = @import("syntax/attrs.zig");
    _ = @import("syntax/link.zig");
    _ = @import("syntax/entities.zig");
    _ = @import("yaml.zig");
    _ = @import("doc/root.zig");
    _ = @import("exporters/core.zig");
    _ = @import("exporters/html.zig");
    _ = @import("exporters/latex.zig");
    _ = @import("exporters/typst.zig");
    _ = @import("exporters/json.zig");
    _ = @import("exporters/epub.zig");
    _ = @import("exporters/docx.zig");
    _ = @import("exporters/texmath.zig");
    _ = @import("exporters/xhtml.zig");
    _ = @import("exporters/zip.zig");
    _ = @import("exporters/widgets.zig");
    _ = @import("exporters/highlight.zig");
    _ = @import("canvas/root.zig");
    _ = @import("tests.zig");
}
