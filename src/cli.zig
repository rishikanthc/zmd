//! zmd CLI: markdown on stdin (or FILE) → HTML or an AST dump, or a
//! resolved document exported through one of the exporters.
//!
//!   zmd [--ast] [--commonmark | --all] [--math] [--wikilinks] [FILE]
//!   zmd --to html|latex|typst|json|epub|docx [FILE]
//!   zmd canvas inspect|to-canvas|from-canvas [FILE]
//!   zmd template render|batch|validate|help ...
//!   zmd --version
//!
//! Without --to: the raw parse, GFM by default; md2html-compatible on
//! stdin/stdout, which is how the conformance runner drives it. With --to:
//! the all-extensions preset, resolved, through zmd's vanilla exporters. Images and
//! other files a document names are read relative to FILE (or the current
//! directory for stdin).
//!
//! `zmd canvas` works on Markdown canvases (docs/canvas.md): `inspect`
//! prints a canvas file's decoded layout, `to-canvas` converts it to a
//! JSON Canvas `.canvas` file, `from-canvas` converts a `.canvas` file to a
//! Markdown canvas.
//!
//! `zmd template` renders data into Markdown with the template language
//! (docs/templates.md); `zmd template --help` lists its commands.
//!
//! Exit status: 0 on success, 1 on a failure, 2 on a usage error.

const std = @import("std");
const zmd = @import("zmd");
const template_cli = @import("template_cli.zig");
const version = @import("build_options").version;

const usage =
    \\usage: zmd [--ast] [--commonmark|--all] [--math] [--wikilinks] [FILE]
    \\       zmd --to html|latex|typst|json|epub|docx [FILE]
    \\       zmd canvas inspect|to-canvas|from-canvas [FILE]
    \\       zmd template render|batch|validate|help ...
    \\       zmd --version
    \\
    \\Reads FILE, or stdin. Without --to, writes the raw parse as HTML (GFM by
    \\default) or, with --ast, as a tree. With --to, resolves the document
    \\(all extensions by default) and exports it; epub and docx are binary.
    \\Syntax options also apply to exports, e.g. --to html --commonmark.
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "canvas")) return canvasCmd(io, gpa, args[2..]);
    if (args.len > 1 and std.mem.eql(u8, args[1], "template")) {
        const arena = init.arena.allocator();
        const sub = try arena.alloc([]const u8, args.len - 1);
        for (args[1..], sub) |a, *s| s.* = a;
        std.process.exit(template_cli.main(io, arena, sub));
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-v"))) return write(io, "zmd " ++ version ++ "\n");

    var preset: ?zmd.Options = null;
    var math = false;
    var wikilinks = false;
    var ast = false;
    var to: ?Format = null;
    var path: ?[]const u8 = null;
    var k: usize = 1;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "--to")) {
            k += 1;
            if (k == args.len) usageError("--to needs a format: html, latex, typst, json, epub or docx");
            to = std.meta.stringToEnum(Format, args[k]) orelse usageError("--to: html, latex, typst, json, epub or docx");
        } else if (std.mem.eql(u8, a, "--ast")) {
            ast = true;
        } else if (std.mem.eql(u8, a, "--commonmark")) {
            preset = .commonmark;
            math = false;
            wikilinks = false;
        } else if (std.mem.eql(u8, a, "--all")) {
            preset = .all;
            math = false;
            wikilinks = false;
        } else if (std.mem.eql(u8, a, "--math")) {
            math = true;
        } else if (std.mem.eql(u8, a, "--wikilinks")) {
            wikilinks = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return write(io, usage);
        } else if (a.len > 1 and a[0] == '-') {
            usageErrorFmt("unknown option {s}", .{a});
        } else if (path != null) {
            usageError("more than one FILE");
        } else path = a;
    }

    var opts = preset orelse (if (to != null) zmd.Options.all else zmd.Options.gfm);
    opts.math = opts.math or math;
    opts.wikilinks = opts.wikilinks or wikilinks;

    const input = readInput(io, gpa, path);
    defer gpa.free(input);

    if (to) |format| return exportDoc(io, gpa, input, path, format, opts);

    var parser = zmd.Parser.init(gpa);
    defer parser.deinit();
    var nodes: std.ArrayList(zmd.Node) = .empty;
    defer nodes.deinit(gpa);
    try parser.parse(input, opts, &nodes);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (ast) try dump(gpa, &out, input, nodes.items) else try zmd.html.render(gpa, &out, input, nodes.items);
    try write(io, out.items);
}

fn usageError(msg: []const u8) noreturn {
    usageErrorFmt("{s}", .{msg});
}

fn usageErrorFmt(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmd: " ++ fmt ++ "\n" ++ usage, args);
    std.process.exit(2);
}

/// FILE, or stdin; exits with a message when it can't be read.
fn readInput(io: std.Io, gpa: std.mem.Allocator, path: ?[]const u8) []u8 {
    if (path) |p| return std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .unlimited) catch |e| {
        std.debug.print("zmd: {s}: {s}\n", .{ p, @errorName(e) });
        std.process.exit(1);
    };
    var buf: [16384]u8 = undefined;
    var fr = std.Io.File.stdin().reader(io, &buf);
    return fr.interface.allocRemaining(gpa, .unlimited) catch |e| {
        std.debug.print("zmd: stdin: {s}\n", .{@errorName(e)});
        std.process.exit(1);
    };
}

const CanvasCmd = enum { inspect, @"to-canvas", @"from-canvas" };

fn canvasCmd(io: std.Io, gpa: std.mem.Allocator, args: []const [:0]const u8) !void {
    const canvas_usage = "usage: zmd canvas inspect|to-canvas|from-canvas [FILE]\n" ++
        "  inspect      the decoded layout of a Markdown canvas, and whether its body matches\n" ++
        "  to-canvas    Markdown canvas → JSON Canvas (.canvas)\n" ++
        "  from-canvas  JSON Canvas (.canvas) → Markdown canvas\n";
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) return write(io, canvas_usage);
    if (args.len == 0 or args.len > 2) {
        std.debug.print("{s}", .{canvas_usage});
        std.process.exit(2);
    }
    const cmd = std.meta.stringToEnum(CanvasCmd, args[0]) orelse {
        std.debug.print("zmd: unknown canvas command {s}\n{s}", .{ args[0], canvas_usage });
        std.process.exit(2);
    };
    const input = readInput(io, gpa, if (args.len > 1) args[1] else null);
    defer gpa.free(input);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cv = zmd.canvas;
    var diag: cv.Diagnostic = .{};
    const out = switch (cmd) {
        .inspect => blk: {
            const s = cv.file.split(input);
            if (s.key == null) {
                std.debug.print("zmd: no canvas: key in the frontmatter\n", .{});
                std.process.exit(1);
            }
            const l = cv.load(a, input, .{ .check_hash = false }, &diag) catch |e| fatal(e, diag);
            const c = l.canvas.?;
            const stale = if (c.hash) |h| !std.mem.eql(u8, &h, &cv.format.bodyHash(l.body)) else false;
            var o: std.ArrayList(u8) = .empty;
            try o.appendSlice(a, try cv.format.writeJson(a, &c, .payload, .{ .pretty = true }));
            const status = if (c.hash == null) "no hash" else if (stale) "STALE (changed since the layout was written)" else "matches the layout";
            const value_len = (try cv.file.cleanValue(a, s.value)).len;
            try o.print(a, "# {d} nodes, {d} edges; value {d} bytes; body {d} bytes, {s}\n", .{ c.nodes.len, c.edges.len, value_len, l.body.len, status });
            break :blk o.items;
        },
        .@"to-canvas" => cv.jsoncanvas.fromMarkdown(a, input, .{}, &diag) catch |e| fatal(e, diag),
        .@"from-canvas" => blk: {
            const saved = cv.jsoncanvas.toMarkdown(a, input, .{}, &diag) catch |e| fatal(e, diag);
            for (saved.not_portable) |i| std.debug.print("zmd: warning: node {d} may merge with a neighbor in other Markdown readers\n", .{i});
            break :blk saved.bytes;
        },
    };
    try write(io, out);
}

fn fatal(e: anyerror, diag: zmd.canvas.Diagnostic) noreturn {
    std.debug.print("zmd: {s}{s}{s}\n", .{ @errorName(e), if (diag.msg.len > 0) ": " else "", diag.msg });
    std.process.exit(1);
}

const Format = enum { html, latex, typst, json, epub, docx };

/// Reads the files a document names (images, includes) relative to the input's directory.
const Files = struct {
    io: std.Io,
    a: std.mem.Allocator,
    dir: []const u8,

    fn read(ctx: ?*anyopaque, p: []const u8) anyerror!?[]const u8 {
        const f: *Files = @ptrCast(@alignCast(ctx.?));
        const full = if (std.fs.path.isAbsolute(p)) p else try std.fs.path.join(f.a, &.{ f.dir, p });
        return std.Io.Dir.cwd().readFileAlloc(f.io, full, f.a, .unlimited) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }
};

/// Resolve `input` and export it through a vanilla exporter; warnings to stderr.
fn exportDoc(io: std.Io, gpa: std.mem.Allocator, input: []const u8, path: ?[]const u8, format: Format, parse: zmd.Options) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var files: Files = .{ .io = io, .a = a, .dir = if (path) |p| std.fs.path.dirname(p) orelse "." else "." };
    const reader: zmd.exporters.core.FileReader = .{ .ctx = &files, .read = Files.read };
    const d = try zmd.doc.build(a, input, .{ .parse = parse });
    const out = switch (format) {
        .html => try zmd.exporters.html.render(a, &d, .{ .standalone = true }),
        .latex => try zmd.exporters.latex.render(a, &d, .{ .standalone = true }),
        .typst => try zmd.exporters.typst.render(a, &d, .{ .standalone = true }),
        .json => try zmd.exporters.json.render(a, &d, .{}),
        .epub => try zmd.exporters.epub.render(a, &d, .{ .files = reader }),
        .docx => try zmd.exporters.docx.render(a, &d, .{ .files = reader }),
    };
    for (out.warnings) |w| std.debug.print("zmd: warning: {s}\n", .{w});
    try write(io, out.bytes);
}

fn write(io: std.Io, bytes: []const u8) !void {
    var buf: [65536]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}

/// Indented tree: kind, content range, outer range (when different), flags,
/// aux, and a preview of text.
fn dump(gpa: std.mem.Allocator, out: *std.ArrayList(u8), src: []const u8, nodes: []const zmd.Node) !void {
    var depth: std.ArrayList(u32) = .empty;
    defer depth.deinit(gpa);
    for (nodes, 0..) |n, i| {
        while (depth.items.len > 0 and depth.items[depth.items.len - 1] != n.parent) _ = depth.pop();
        try out.appendNTimes(gpa, ' ', depth.items.len * 2);
        try out.print(gpa, "{s} [{d}..{d}]", .{ @tagName(n.kind), n.off, n.off + n.len });
        if (n.outer_off != n.off or n.outer_len != n.len) try out.print(gpa, " outer[{d}..{d}]", .{ n.outer_off, n.outer_off + n.outer_len });
        if (n.flags != 0) try out.print(gpa, " flags={d}", .{n.flags});
        if (n.aux_len != 0) try out.print(gpa, " aux=\"{s}\"", .{n.aux(src)});
        if (n.kind == .text or n.kind == .code_span) {
            const s = n.content(src);
            try out.appendSlice(gpa, " \"");
            for (s[0..@min(s.len, 48)]) |c| {
                if (c == '\n') try out.appendSlice(gpa, "\\n") else try out.append(gpa, c);
            }
            if (s.len > 48) try out.appendSlice(gpa, "…");
            try out.append(gpa, '"');
        }
        try out.append(gpa, '\n');
        try depth.append(gpa, @intCast(i));
    }
}
