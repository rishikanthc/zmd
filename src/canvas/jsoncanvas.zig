//! Plain JSON Canvas 1.0 (https://jsoncanvas.org, Obsidian's `.canvas`)
//! ⇄ the canvas model and Markdown canvas files. The two hold the same
//! data: a `.canvas` file carries each text node's Markdown inline, a
//! Markdown canvas carries it in the body. Unknown keys survive both ways.

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("format.zig");
const file = @import("file.zig");

/// A `.canvas` file → the canvas (text inline in `Node.text`).
pub fn parse(a: Allocator, json: []const u8, diag: *format.Diagnostic) format.Error!format.Canvas {
    return format.parseJson(a, json, .json_canvas, diag);
}

/// The canvas → a `.canvas` file (pretty: one node or edge per line).
pub fn write(a: Allocator, c: *const format.Canvas, opts: format.WriteOptions) Allocator.Error![]u8 {
    return format.writeJson(a, c, .json_canvas, opts);
}

/// A `.canvas` file → a Markdown canvas file.
pub fn toMarkdown(a: Allocator, json: []const u8, opts: file.SaveOptions, diag: *format.Diagnostic) file.Error!file.Saved {
    var c = try parse(a, json, diag);
    return file.save(a, &c, opts, diag);
}

/// A Markdown canvas file → a `.canvas` file. A file with no `canvas:`
/// key becomes one text node holding the whole body.
pub fn fromMarkdown(a: Allocator, md: []const u8, opts: file.LoadOptions, diag: *format.Diagnostic) file.Error![]u8 {
    const l = try file.load(a, md, opts, diag);
    var c = l.canvas orelse single(a, l.body) catch return error.OutOfMemory;
    for (c.nodes) |*n| n.range = null;
    c.hash = null;
    return write(a, &c, .{ .pretty = true });
}

/// A canvas of one text node holding `text` (opening a plain Markdown file
/// as a canvas).
pub fn single(a: Allocator, text: []const u8) Allocator.Error!format.Canvas {
    const nodes = try a.alloc(format.Node, 1);
    nodes[0] = .{ .id = "0000000000000000", .x = 0, .y = 0, .width = 640, .height = 480, .text = text };
    return .{ .nodes = nodes };
}

const testing = std.testing;

test "json canvas: .canvas → .md → .canvas is lossless" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: format.Diagnostic = .{};
    const src =
        "{\n" ++
        "\t\"nodes\":[\n" ++
        "\t\t{\"id\":\"6f0ad84f44ce9c17\",\"type\":\"text\",\"x\":-130,\"y\":-60,\"width\":250,\"height\":60,\"color\":\"1\",\"text\":\"# Hello\\n\\n- a\\n- b\"},\n" ++
        "\t\t{\"id\":\"a1b2c3d4e5f60718\",\"type\":\"text\",\"x\":200,\"y\":-60,\"width\":250,\"height\":60,\"text\":\"- c\\n- d\"},\n" ++
        "\t\t{\"id\":\"g\",\"type\":\"group\",\"x\":-200,\"y\":-100,\"width\":800,\"height\":400,\"label\":\"Group\"},\n" ++
        "\t\t{\"id\":\"f\",\"type\":\"file\",\"x\":0,\"y\":200,\"width\":400,\"height\":400,\"file\":\"Attachments/p.png\",\"extra\":1}\n" ++
        "\t],\n" ++
        "\t\"edges\":[\n" ++
        "\t\t{\"id\":\"e\",\"fromNode\":\"6f0ad84f44ce9c17\",\"fromSide\":\"right\",\"toNode\":\"a1b2c3d4e5f60718\",\"toSide\":\"left\",\"toEnd\":\"arrow\"}\n" ++
        "\t],\n" ++
        "\t\"x-app\":{\"zoom\":1.5}\n" ++
        "}\n";
    const md = try toMarkdown(a, src, .{}, &diag);
    // the body is the text nodes, kept apart (two lists)
    try testing.expect(std.mem.indexOf(u8, md.bytes, "- b\n\n<!-- -->\n\n- c") != null);
    const back = try fromMarkdown(a, md.bytes, .{}, &diag);
    try testing.expectEqualStrings(src, back);
}

test "json canvas: plain Markdown opens as one node" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: format.Diagnostic = .{};
    const out = try fromMarkdown(a, "---\ntitle: x\n---\n# Doc\n", .{}, &diag);
    const c = try parse(a, out, &diag);
    try testing.expectEqual(@as(usize, 1), c.nodes.len);
    try testing.expectEqualStrings("# Doc\n", c.nodes[0].text.?);
}
