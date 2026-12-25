//! The documentation's HTML renderer: a real zmd exporter extension.
const std = @import("std");
const zmd = @import("zmd");
const html = zmd.exporters.html;

fn note(_: ?*anyopaque, w: *html.Writer, i: u32) anyerror!void {
    try w.raw("<aside class=\"doc-note\" aria-label=\"Note\"><span class=\"note-label\">Note</span>");
    try w.blocks(i);
    try w.raw("</aside>\n");
}

// The reading site uses plain headings; downloaded documents retain the
// standard exporter's section numbering. Resolution and anchors stay intact.
fn heading(_: ?*anyopaque, w: *html.Writer, i: u32) anyerror!bool {
    if (w.doc.nodes[i].kind != .heading) return false;
    const level = w.doc.nodes[i].flags & 7;
    try w.raw(try std.fmt.allocPrint(w.a, "<h{d}>", .{level}));
    try w.inlines(i);
    try w.raw(try std.fmt.allocPrint(w.a, "</h{d}>\n", .{level}));
    return true;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedMarkdownFile;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    const doc = try zmd.doc.build(arena, source, .{});
    const extension: html.Extension = .{
        .containers = &.{.{ .name = "note", .render = note }},
        .block = heading,
    };
    const output = try html.render(arena, &doc, .{
        .extensions = &.{extension},
        .highlight = true,
    });
    for (output.warnings) |warning| std.debug.print("docs: {s}\n", .{warning});
    var buffer: [65536]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    try writer.interface.writeAll(output.bytes);
    try writer.interface.flush();
}
