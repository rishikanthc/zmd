//! Throughput benchmark: zmd vs md4c.
//!
//!   zig build tools && zig-out/bin/zmd-bench bench/corpus/*.md
//!
//! Two workloads per corpus file:
//!   parse  markdown -> structure. zmd builds its full flat AST; md4c runs its
//!          SAX parser with no-op callbacks (it has no AST to build).
//!   html   markdown -> HTML string, each engine's own renderer.
//!
//! Each cell is the best of 7 timed samples, each sample looping for ~100 ms.

const std = @import("std");
const md4c = @import("md4c.zig");
const engines_extra = @import("engines.zig");

const Io = std.Io;
const alloc = std.heap.c_allocator; // same malloc md4c uses

pub const Engine = struct {
    name: []const u8,
    parse: *const fn ([]const u8) anyerror!usize,
    html: *const fn ([]const u8, *std.ArrayList(u8)) anyerror!void,
};

// ---- md4c ----

fn nop(_: c_int, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
fn nopText(_: c_int, _: [*]const u8, _: c_uint, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}
const md4c_flags = md4c.DIALECT_GITHUB | md4c.FLAG_LATEXMATHSPANS;
const md4c_parser = md4c.Parser{
    .flags = md4c_flags,
    .enter_block = nop,
    .leave_block = nop,
    .enter_span = nop,
    .leave_span = nop,
    .text = nopText,
};

fn md4cParse(src: []const u8) !usize {
    if (md4c.md_parse(src.ptr, @intCast(src.len), &md4c_parser, null) != 0) return error.Md4c;
    return 0;
}

fn md4cOut(p: [*]const u8, n: c_uint, ud: ?*anyopaque) callconv(.c) void {
    const out: *std.ArrayList(u8) = @ptrCast(@alignCast(ud));
    out.appendSlice(alloc, p[0..n]) catch {};
}

fn md4cHtml(src: []const u8, out: *std.ArrayList(u8)) !void {
    if (md4c.md_html(src.ptr, @intCast(src.len), md4cOut, out, md4c_flags, 0) != 0) return error.Md4c;
}

const engines = engines_extra.list ++ [_]Engine{
    .{ .name = "md4c", .parse = md4cParse, .html = md4cHtml },
};

// ---- harness ----

const Mode = enum { parse, html };

fn now(io: Io) i96 {
    return Io.Clock.now(.awake, io).nanoseconds;
}

fn runOnce(e: Engine, mode: Mode, src: []const u8, out: *std.ArrayList(u8)) !void {
    switch (mode) {
        .parse => std.mem.doNotOptimizeAway(try e.parse(src)),
        .html => {
            out.clearRetainingCapacity();
            try e.html(src, out);
            std.mem.doNotOptimizeAway(out.items.len);
        },
    }
}

/// Best-of-7 throughput in MB/s.
fn measure(io: Io, e: Engine, mode: Mode, src: []const u8) !f64 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    // Calibrate: iterations to fill ~100 ms.
    try runOnce(e, mode, src, &out);
    const t0 = now(io);
    try runOnce(e, mode, src, &out);
    const one: f64 = @floatFromInt(@max(now(io) - t0, 1));
    const iters: usize = @max(1, @as(usize, @intFromFloat(100e6 / one)));

    var best: f64 = std.math.inf(f64);
    for (0..7) |_| {
        const s = now(io);
        for (0..iters) |_| try runOnce(e, mode, src, &out);
        const ns: f64 = @floatFromInt(now(io) - s);
        best = @min(best, ns / @as(f64, @floatFromInt(iters)));
    }
    return @as(f64, @floatFromInt(src.len)) / (1024.0 * 1024.0) / (best / 1e9);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var wbuf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(io, &wbuf);
    const w = &fw.interface;

    if (args.len < 2) {
        try w.writeAll("usage: zmd-bench FILE.md...\n");
        try w.flush();
        return;
    }

    try w.writeAll("throughput in MB/s (higher is better), best of 7\n\n");
    try w.print("{s:<16} {s:>9}", .{ "corpus", "size" });
    inline for (.{ "parse", "html" }) |m| {
        inline for (engines) |e| try w.print(" {s:>13}", .{m ++ ":" ++ e.name});
    }
    try w.writeAll("\n");
    try w.flush();

    for (args[1..]) |path| {
        const src = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
        defer alloc.free(src);
        try w.print("{s:<16} {d:>8}K", .{ std.fs.path.basename(path), src.len / 1024 });
        inline for (.{ Mode.parse, Mode.html }) |mode| {
            inline for (engines) |e| try w.print(" {d:>13.0}", .{try measure(io, e, mode, src)});
        }
        try w.writeAll("\n");
        try w.flush();
    }
}
