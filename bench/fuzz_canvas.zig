//! Canvas fuzzer: random canvases (token-soup Markdown in the text nodes,
//! random geometry, edges and unknown keys) saved and loaded back, checked
//! for a lossless, idempotent round trip; plus mutated `jc1.` values and
//! payload JSON thrown at the decoder, which must fail cleanly. ReleaseSafe.
//!
//!   zig build fuzz-canvas && zig-out/bin/zmd-fuzz-canvas SECONDS [SEED]
//!
//! On a failure the canvas is written to fuzz-canvas-crash-SEED.canvas.

const std = @import("std");
const zmd = @import("zmd");
const cv = zmd.canvas;
const tokens = @import("fuzz.zig").tokens;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds: i96 = if (args.len > 1) try std.fmt.parseInt(i96, args[1], 10) else 10;
    const seed: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();

    const deadline = std.Io.Clock.now(.awake, io).nanoseconds + seconds * std.time.ns_per_s;
    var iters: usize = 0;
    var non_portable: usize = 0;
    var text_nodes: usize = 0;
    var rejected: usize = 0;
    while (std.Io.Clock.now(.awake, io).nanoseconds < deadline) : (iters += 1) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var c = try randomCanvas(a, r);
        for (c.nodes) |n| text_nodes += @intFromBool(n.type == .text);
        const json = try cv.jsoncanvas.write(a, &c, .{});
        roundTrip(a, r, &c, &non_portable, &rejected) catch |e| {
            const name = try std.fmt.allocPrint(a, "fuzz-canvas-crash-{d}.canvas", .{seed});
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = json });
            std.debug.print("iteration {d}: {s}; canvas written to {s}\n", .{ iters, @errorName(e), name });
            return e;
        };
    }
    std.debug.print("{d} canvases, {d} text nodes ({d} not portable), {d} mutated inputs rejected cleanly\n", .{ iters, text_nodes, non_portable, rejected });
}

fn randomText(a: std.mem.Allocator, r: std.Random) ![]u8 {
    var t: std.ArrayList(u8) = .empty;
    for (0..r.uintLessThan(usize, 40)) |_| try t.appendSlice(a, tokens[r.uintLessThan(usize, tokens.len)]);
    return t.items;
}

fn randomCanvas(a: std.mem.Allocator, r: std.Random) !cv.Canvas {
    const n = r.uintLessThan(usize, 10);
    const nodes = try a.alloc(cv.Node, n);
    for (nodes, 0..) |*nd, i| {
        const t = r.enumValue(cv.NodeType);
        nd.* = .{
            .id = try std.fmt.allocPrint(a, "{x:0>16}", .{r.int(u64) ^ i}),
            .type = t,
            .type_name = if (t == .other) "sticky" else @tagName(t),
            .x = @floatFromInt(r.intRangeAtMost(i32, -5000, 5000)),
            .y = @floatFromInt(r.intRangeAtMost(i32, -5000, 5000)),
            .width = if (r.boolean()) 320 else 320.25,
            .height = 180,
            .color = if (r.boolean()) "3" else null,
            .text = if (t == .text or (t == .other and r.boolean())) try randomText(a, r) else null,
            .file = if (t == .file) "a/b.png" else null,
            .url = if (t == .link) "https://x.io/?q=\"1\"" else null,
            .label = if (t == .group and r.boolean()) try randomText(a, r) else null,
            .background_style = if (t == .group and r.boolean()) r.enumValue(cv.BackgroundStyle) else null,
            .extra = if (r.uintLessThan(u8, 4) == 0) &.{.{ .key = "x-k", .json = "{\"a\":[1,2.5,\"s\"]}" }} else &.{},
        };
    }
    var edges: std.ArrayList(cv.Edge) = .empty;
    if (n > 0) for (0..r.uintLessThan(usize, 6)) |k| {
        try edges.append(a, .{
            .id = try std.fmt.allocPrint(a, "e{d}", .{k}),
            .from_node = nodes[r.uintLessThan(usize, n)].id,
            .to_node = nodes[r.uintLessThan(usize, n)].id,
            .from_side = if (r.boolean()) r.enumValue(cv.Side) else null,
            .to_end = if (r.boolean()) r.enumValue(cv.End) else null,
            .label = if (r.boolean()) try randomText(a, r) else null,
        });
    };
    return .{ .nodes = nodes, .edges = edges.items };
}

fn roundTrip(a: std.mem.Allocator, r: std.Random, c: *cv.Canvas, non_portable: *usize, rejected: *usize) !void {
    var diag: cv.Diagnostic = .{};
    const opts = [_]zmd.Options{ .gfm, .all, .docma, .commonmark };
    const parse = opts[r.uintLessThan(usize, opts.len)];
    const texts = try a.alloc(?[]const u8, c.nodes.len);
    for (c.nodes, texts) |n, *t| t.* = n.text;

    const saved = try cv.save(a, c, .{ .parse = parse, .wrap = if (r.boolean()) 0 else 60, .file = if (r.boolean()) "---\ntitle: x\n---\n" else null }, &diag);
    non_portable.* += saved.not_portable.len;
    const l = try cv.load(a, saved.bytes, .{}, &diag);
    const back = l.canvas orelse return error.NoCanvas;
    if (back.nodes.len != c.nodes.len or back.edges.len != c.edges.len) return error.CountMismatch;
    for (c.nodes, back.nodes, texts) |x, y, t| {
        if (!std.mem.eql(u8, x.id, y.id) or x.x != y.x or x.width != y.width or x.type != y.type) return error.NodeMismatch;
        if (x.type == .text and !std.mem.eql(u8, t.?, y.text.?)) return error.TextMismatch;
        if (x.type == .other and t != null and !std.mem.eql(u8, t.?, y.text.?)) return error.TextMismatch;
        if (!std.mem.eql(u8, x.label orelse "", y.label orelse "")) return error.LabelMismatch;
    }
    // saving what was loaded writes the same file
    var again = back;
    const saved2 = try cv.save(a, &again, .{ .file = saved.bytes, .parse = parse, .wrap = if (std.mem.indexOfScalar(u8, std.mem.trimEnd(u8, cv.file.split(saved.bytes).value, "\n"), '\n') != null) 60 else 0 }, &diag);
    if (!std.mem.eql(u8, saved.bytes, saved2.bytes)) return error.NotIdempotent;
    // the JSON Canvas form round-trips too
    const j1 = try cv.jsoncanvas.fromMarkdown(a, saved.bytes, .{}, &diag);
    const j2 = try cv.jsoncanvas.fromMarkdown(a, (try cv.jsoncanvas.toMarkdown(a, j1, .{ .parse = parse }, &diag)).bytes, .{}, &diag);
    if (!std.mem.eql(u8, j1, j2)) return error.JsonCanvasMismatch;

    // mutations must fail cleanly (or decode to something valid)
    const s = cv.file.split(saved.bytes);
    const value = try a.dupe(u8, try cv.file.cleanValue(a, s.value));
    for (0..r.uintLessThan(usize, 4) + 1) |_| {
        const at = r.uintLessThan(usize, value.len);
        value[at] = "ABCxyz019-_.=!"[r.uintLessThan(usize, 14)];
    }
    if (cv.decode(a, value, .{ .max_payload = 1 << 20 }, &diag)) |_| {} else |_| rejected.* += 1;
    const pj = try cv.format.writeJson(a, &(try cv.decode(a, try cv.file.cleanValue(a, s.value), .{}, &diag)), .payload, .{});
    const m = try a.dupe(u8, pj);
    for (0..r.uintLessThan(usize, 4) + 1) |_| m[r.uintLessThan(usize, m.len)] = "{}[]\",:0-e.tn \\"[r.uintLessThan(usize, 16)];
    if (cv.format.parseJson(a, m, .payload, &diag)) |_| {} else |_| rejected.* += 1;
    // a body edited outside, loaded without the hash check: ranges are
    // validated against it, never trusted
    const cut = saved.bytes[0 .. saved.body_start + r.uintLessThan(usize, saved.bytes.len - saved.body_start + 1)];
    if (cv.load(a, cut, .{ .check_hash = false }, &diag)) |_| {} else |_| rejected.* += 1;
}
