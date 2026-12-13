//! The zmd engine for the benchmark harness.
const std = @import("std");
const zmd = @import("zmd");
const Engine = @import("bench.zig").Engine;

const alloc = std.heap.c_allocator;
const opts: zmd.Options = .{ .math = true }; // GFM + math, matching md4c's flags

// One long-lived parser + node buffer: the steady state of an editor.
var parser: ?zmd.Parser = null;
var nodes: std.ArrayList(zmd.Node) = .empty;

fn get() *zmd.Parser {
    if (parser == null) parser = zmd.Parser.init(alloc);
    return &parser.?;
}

fn parse(src: []const u8) anyerror!usize {
    try get().parse(src, opts, &nodes);
    return nodes.items.len;
}

fn html(src: []const u8, out: *std.ArrayList(u8)) anyerror!void {
    try get().parse(src, opts, &nodes);
    try zmd.html.render(alloc, out, src, nodes.items);
}

pub const list = [_]Engine{.{ .name = "zmd", .parse = parse, .html = html }};
