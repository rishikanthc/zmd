//! A reference WebAssembly module for a canvas app: one live
//! `zmd.canvas.Model` and the calls a web canvas editor needs around it.
//! `zig build canvas-wasm` → zig-out/bin/zmd-canvas.wasm; smoke.mjs drives
//! it from Node. An app copies this (as mdpad has its own src/wasm.zig) and
//! grows it: zmd is the core, the shim is the app's.
//!
//! Boundary: structure crosses as JSON in JSON Canvas form (a node spec is
//! one node object, `{"id":…,"type":"text","x":…,…}`); text crosses as raw
//! UTF-8 with byte offsets (convert from UTF-16 in JS, as mdpad does).
//! Results land in one output buffer: `cv_out_ptr` / `cv_out_len`. Calls
//! return ≥ 0 on success, a negative code on failure (message in the
//! output buffer).

const std = @import("std");
const zmd = @import("zmd");
const cv = zmd.canvas;

const gpa = std.heap.wasm_allocator;

// Freestanding: no stderr. zmd's debug-only verifier references
// std.debug.print; route it to an Io that does nothing.
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io: std.Io = std.Io.failing;

var model: ?*cv.Model = null;
var out: std.ArrayList(u8) = .empty;
var not_portable: u32 = 0;

const E_NOMEM = -1;
const E_TOOBIG = -2;
const E_INVAL = -3;
const E_CANVAS = -4;
const E_STALE = -5;
const E_DUPID = -6;
const E_NOTFOUND = -7;

fn code(err: cv.model.Error) i32 {
    return switch (err) {
        error.OutOfMemory => E_NOMEM,
        error.InputTooLarge, error.PayloadTooLarge => E_TOOBIG,
        error.InvalidCanvas, error.UnsupportedCodec, error.UnsupportedVersion => E_CANVAS,
        error.CanvasStale => E_STALE,
        error.DuplicateId => E_DUPID,
        error.NoSuchNode => E_NOTFOUND,
        error.InvalidGeometry => E_INVAL,
    };
}

fn failWith(err: cv.model.Error, diag: cv.Diagnostic) i32 {
    setOut(if (diag.msg.len > 0) diag.msg else @errorName(err)) catch {};
    return code(err);
}

fn setOut(bytes: []const u8) !void {
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, bytes);
}

fn slice(p: ?[*]const u8, n: usize) []const u8 {
    return if (p) |q| q[0..n] else "";
}

fn replace(m: *cv.Model) void {
    if (model) |old| old.destroy();
    model = m;
}

// ---- memory ----

export fn cv_alloc(n: usize) ?[*]u8 {
    const s = gpa.alloc(u8, @max(n, 1)) catch return null;
    return s.ptr;
}

export fn cv_free(p: [*]u8, n: usize) void {
    gpa.free(p[0..@max(n, 1)]);
}

export fn cv_out_ptr() [*]const u8 {
    return out.items.ptr;
}

export fn cv_out_len() usize {
    return out.items.len;
}

// ---- the canvas ----

/// A new, empty canvas; `opts` are zmd.Options bits.
export fn cv_init(opts: u32) i32 {
    replace(cv.Model.create(gpa, @bitCast(opts)) catch return E_NOMEM);
    return 0;
}

/// Open a Markdown file (`flags` bit 0: don't check the body hash).
export fn cv_load(p: ?[*]const u8, n: usize, opts: u32, flags: u32) i32 {
    var diag: cv.Diagnostic = .{};
    replace(cv.Model.load(gpa, slice(p, n), @bitCast(opts), .{ .check_hash = flags & 1 == 0 }, &diag) catch |e| return failWith(e, diag));
    return 0;
}

/// Open a JSON Canvas (.canvas) file.
export fn cv_load_json_canvas(p: ?[*]const u8, n: usize, opts: u32) i32 {
    var diag: cv.Diagnostic = .{};
    replace(cv.Model.loadJsonCanvas(gpa, slice(p, n), @bitCast(opts), &diag) catch |e| return failWith(e, diag));
    return 0;
}

/// The Markdown file → output. `cv_not_portable` after: how many text
/// nodes may merge with a neighbor in other readers.
export fn cv_save(wrap: u32) i32 {
    const m = model orelse return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const saved = m.save(arena.allocator(), .{ .wrap = wrap }, &diag) catch |e| return failWith(e, diag);
    not_portable = @intCast(saved.not_portable.len);
    setOut(saved.bytes) catch return E_NOMEM;
    return 0;
}

export fn cv_not_portable() u32 {
    return not_portable;
}

/// The whole canvas (text inline) as JSON Canvas → output: what the app
/// renders after a load.
export fn cv_state() i32 {
    const m = model orelse return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = m.snapshot(arena.allocator()) catch return E_NOMEM;
    setOut(cv.jsoncanvas.write(arena.allocator(), &c, .{}) catch return E_NOMEM) catch return E_NOMEM;
    return 0;
}

// ---- nodes ----

/// One JSON Canvas node object → a node, through the same reader as files.
fn parseNode(a: std.mem.Allocator, json: []const u8, diag: *cv.Diagnostic) !cv.Node {
    const doc = try std.mem.concat(a, u8, &.{ "{\"nodes\":[", json, "]}" });
    const c = try cv.jsoncanvas.parse(a, doc, diag);
    if (c.nodes.len != 1) return error.InvalidCanvas;
    return c.nodes[0];
}

fn parseEdge(a: std.mem.Allocator, json: []const u8, diag: *cv.Diagnostic) !cv.Edge {
    // validated against stub nodes; the model checks the real ones
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return error.InvalidCanvas;
    if (v != .object) return error.InvalidCanvas;
    var stubs: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "fromNode", "toNode" }, 0..) |k, i| {
        const id = v.object.get(k) orelse return error.InvalidCanvas;
        if (id != .string) return error.InvalidCanvas;
        if (i > 0) try stubs.append(a, ',');
        try stubs.print(a, "{{\"id\":{f},\"type\":\"group\",\"x\":0,\"y\":0,\"width\":0,\"height\":0}}", .{std.json.fmt(id.string, .{})});
    }
    const same = std.mem.eql(u8, v.object.get("fromNode").?.string, v.object.get("toNode").?.string);
    const nodes = if (same) stubs.items[0 .. std.mem.indexOfScalar(u8, stubs.items, '}').? + 1] else stubs.items;
    const doc = try std.mem.concat(a, u8, &.{ "{\"nodes\":[", nodes, "],\"edges\":[", json, "]}" });
    const c = try cv.jsoncanvas.parse(a, doc, diag);
    return c.edges[0];
}

export fn cv_node_count() u32 {
    return if (model) |m| @intCast(m.nodeCount()) else 0;
}

export fn cv_find_node(p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    return if (m.findNode(slice(p, n))) |i| @intCast(i) else E_NOTFOUND;
}

/// Add a node (JSON Canvas object; a text node's "text" seeds it) on top.
export fn cv_add_node(p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const spec = parseNode(arena.allocator(), slice(p, n), &diag) catch |e| return failWith(e, diag);
    const i = m.addNode(spec) catch |e| return failWith(e, diag);
    return @intCast(i);
}

/// Replace node `i`'s fields (its text stays).
export fn cv_set_node(i: u32, p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const spec = parseNode(arena.allocator(), slice(p, n), &diag) catch |e| return failWith(e, diag);
    m.setNode(i, spec) catch |e| return failWith(e, diag);
    return 0;
}

export fn cv_set_rect(i: u32, x: f64, y: f64, w: f64, h: f64) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    m.setRect(i, x, y, w, h) catch |e| return code(e);
    return 0;
}

export fn cv_remove_node(i: u32) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    m.removeNode(i);
    return 0;
}

export fn cv_move_node(i: u32, to: u32) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    m.moveNode(i, to);
    return 0;
}

/// Edit text node `i`: replace `del` bytes at `at` (UTF-8 offsets).
export fn cv_edit(i: u32, at: u32, del: u32, p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    _ = m.editText(i, at, del, slice(p, n)) catch |e| return code(e);
    return 0;
}

/// Text node `i`'s Markdown → output.
export fn cv_node_text(i: u32) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    setOut(m.text(i)) catch return E_NOMEM;
    return 0;
}

/// Text node `i` rendered as HTML (its own parse) → output.
export fn cv_node_html(i: u32) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.nodeCount()) return E_INVAL;
    const d = m.doc(i) orelse return E_INVAL;
    out.clearRetainingCapacity();
    zmd.html.render(gpa, &out, d.src.items, d.nodes.items) catch return E_NOMEM;
    return 0;
}

// ---- edges ----

export fn cv_edge_count() u32 {
    return if (model) |m| @intCast(m.edgeCount()) else 0;
}

export fn cv_add_edge(p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const spec = parseEdge(arena.allocator(), slice(p, n), &diag) catch |e| return failWith(e, diag);
    const i = m.addEdge(spec) catch |e| return failWith(e, diag);
    return @intCast(i);
}

export fn cv_set_edge(i: u32, p: ?[*]const u8, n: usize) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.edgeCount()) return E_INVAL;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const spec = parseEdge(arena.allocator(), slice(p, n), &diag) catch |e| return failWith(e, diag);
    m.setEdge(i, spec) catch |e| return failWith(e, diag);
    return 0;
}

export fn cv_remove_edge(i: u32) i32 {
    const m = model orelse return E_INVAL;
    if (i >= m.edgeCount()) return E_INVAL;
    m.removeEdge(i);
    return 0;
}
