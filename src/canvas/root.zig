//! Markdown canvases (docs/canvas.md): an infinite-canvas document stored as
//! one Markdown file. The body is ordinary Markdown holding every text
//! node's content; a `canvas:` frontmatter key holds the layout (JSON Canvas
//! 1.0 with text nodes pointing into the body by byte range), compressed.
//!
//!   format      the data model, its JSON forms, the `jc1.` codec
//!   file        .md file ⇄ canvas: load, save (portable join), frontmatter
//!   jsoncanvas  plain JSON Canvas (.canvas) import / export
//!   Model       a live canvas: geometry, edges, one zmd.Document per text node

pub const format = @import("format.zig");
pub const Canvas = format.Canvas;
pub const Node = format.Node;
pub const Edge = format.Edge;
pub const NodeType = format.NodeType;
pub const Side = format.Side;
pub const End = format.End;
pub const BackgroundStyle = format.BackgroundStyle;
pub const Range = format.Range;
pub const Field = format.Field;
pub const Diagnostic = format.Diagnostic;
pub const Error = format.Error;
pub const decode = format.decode;
pub const encode = format.encode;

pub const file = @import("file.zig");
pub const load = file.load;
pub const save = file.save;

pub const jsoncanvas = @import("jsoncanvas.zig");

pub const model = @import("model.zig");
pub const Model = model.Model;

test {
    _ = format;
    _ = file;
    _ = jsoncanvas;
    _ = model;
}
