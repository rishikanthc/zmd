//! The canvas data model and its two JSON forms (docs/canvas.md):
//!
//!   .payload       what a `canvas:` frontmatter value holds once decoded:
//!                  JSON Canvas 1.0 where a text node carries `"range":
//!                  [start, len]` into the Markdown body instead of `"text"`,
//!                  plus `"v"` and `"hash"`.
//!   .json_canvas   plain JSON Canvas 1.0 (an Obsidian `.canvas` file):
//!                  text inline, no range, no v/hash.
//!
//! and the `jc1.` codec around the payload:
//!
//!   jc1.<base64url, no padding, of deflate-raw(payload JSON, UTF-8)>
//!
//! Unknown keys (on the canvas, a node, an edge) are kept as raw JSON and
//! written back after the known ones, so a round trip loses nothing. All
//! memory comes from the arena passed in. No I/O, no clock: runs in wasm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const deflate = @import("../exporters/zip.zig").deflate;

pub const version: u32 = 1;
/// The codec tag of a `canvas:` value.
pub const prefix = "jc1.";
/// Hex digits of the body hash: the first 8 bytes of SHA-256(body).
pub const hash_len = 16;
pub const Hash = [hash_len]u8;
/// Default cap on a decoded payload, so a small crafted value can't inflate
/// into gigabytes.
pub const default_max_payload: usize = 64 << 20;

pub const Error = error{ InvalidCanvas, UnsupportedCodec, UnsupportedVersion, PayloadTooLarge, OutOfMemory };

/// What went wrong, for the error above (static strings or arena memory).
pub const Diagnostic = struct { msg: []const u8 = "" };

pub const Mode = enum { payload, json_canvas };

/// A text node's bytes in the Markdown body: `body[start..][0..len]`.
pub const Range = struct {
    start: u32,
    len: u32,
    pub fn end(r: Range) u64 {
        return @as(u64, r.start) + r.len;
    }
};

/// Values are ABI (include/zmd.h) — append only.
pub const NodeType = enum(u8) {
    text = 0,
    file = 1,
    link = 2,
    group = 3,
    /// A type JSON Canvas 1.0 doesn't define; `Node.type_name` has it.
    other = 4,
};
pub const Side = enum(u8) { top = 0, right = 1, bottom = 2, left = 3 };
pub const End = enum(u8) { none = 0, arrow = 1 };
pub const BackgroundStyle = enum(u8) { cover = 0, ratio = 1, repeat = 2 };

/// The node keys the format defines (JSON Canvas 1.0, plus `range`); any
/// other key is an extension, kept as a `Field`.
pub const NodeKey = enum { id, type, x, y, width, height, color, text, range, file, subpath, url, label, background, backgroundStyle };

pub fn isNodeKey(k: []const u8) bool {
    return std.meta.stringToEnum(NodeKey, k) != null;
}

/// An unknown key and its value as compact JSON.
pub const Field = struct { key: []const u8, json: []const u8 };

pub const Node = struct {
    id: []const u8,
    type: NodeType = .text,
    /// The `type` string as written (only differs from the tag for .other).
    type_name: []const u8 = "text",
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    /// "1"–"6" (a preset) or "#RRGGBB".
    color: ?[]const u8 = null,
    /// A text node's Markdown (filled from the body on load).
    text: ?[]const u8 = null,
    /// Where `text` sits in the body (payload form).
    range: ?Range = null,
    file: ?[]const u8 = null,
    subpath: ?[]const u8 = null,
    url: ?[]const u8 = null,
    label: ?[]const u8 = null,
    background: ?[]const u8 = null,
    background_style: ?BackgroundStyle = null,
    extra: []const Field = &.{},
};

pub const Edge = struct {
    id: []const u8,
    from_node: []const u8,
    to_node: []const u8,
    from_side: ?Side = null,
    to_side: ?Side = null,
    from_end: ?End = null,
    to_end: ?End = null,
    color: ?[]const u8 = null,
    label: ?[]const u8 = null,
    extra: []const Field = &.{},
};

/// Nodes are in z-order (first is bottom-most), as JSON Canvas specifies.
pub const Canvas = struct {
    version: u32 = version,
    /// Hash of the body this payload was written with (payload form).
    hash: ?Hash = null,
    nodes: []Node = &.{},
    edges: []Edge = &.{},
    extra: []const Field = &.{},

    pub fn findNode(c: *const Canvas, id: []const u8) ?usize {
        for (c.nodes, 0..) |n, i| if (std.mem.eql(u8, n.id, id)) return i;
        return null;
    }

    pub fn findEdge(c: *const Canvas, id: []const u8) ?usize {
        for (c.edges, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) return i;
        return null;
    }
};

/// The first 8 bytes of SHA-256(body), lowercase hex.
pub fn bodyHash(body: []const u8) Hash {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &d, .{});
    return std.fmt.bytesToHex(d[0..8], .lower);
}

// ------------------------------------------------------------------ codec

pub const DecodeOptions = struct { max_payload: usize = default_max_payload };

/// A `canvas:` value (`jc1.…`; ASCII whitespace anywhere is ignored) → the
/// canvas it encodes, text nodes carrying ranges.
pub fn decode(a: Allocator, value: []const u8, opts: DecodeOptions, diag: *Diagnostic) Error!Canvas {
    const json = try decodeToJson(a, value, opts, diag);
    return parseJson(a, json, .payload, diag);
}

/// A `canvas:` value → the payload JSON it encodes (for inspection).
pub fn decodeToJson(a: Allocator, value: []const u8, opts: DecodeOptions, diag: *Diagnostic) Error![]u8 {
    var packed_: std.ArrayList(u8) = try .initCapacity(a, value.len);
    for (value) |c| switch (c) {
        ' ', '\t', '\n', '\r' => {},
        else => packed_.appendAssumeCapacity(c),
    };
    var s: []const u8 = packed_.items;
    if (!std.mem.startsWith(u8, s, prefix)) return fail(diag, error.UnsupportedCodec, "canvas value doesn't start with jc1.");
    s = std.mem.trimEnd(u8, s[prefix.len..], "=");
    const dec = std.base64.url_safe_no_pad.Decoder;
    const n = dec.calcSizeForSlice(s) catch return fail(diag, error.InvalidCanvas, "canvas value isn't base64url");
    const raw = try a.alloc(u8, n);
    dec.decode(raw, s) catch return fail(diag, error.InvalidCanvas, "canvas value isn't base64url");

    var in: std.Io.Reader = .fixed(raw);
    const window = try a.alloc(u8, flate.max_window_len);
    // the decompressor's state is large: on the heap, not the (wasm) stack
    const d = try a.create(flate.Decompress);
    d.* = .init(&in, .raw, window);
    return d.reader.allocRemaining(a, .limited(opts.max_payload)) catch |e| switch (e) {
        error.StreamTooLong => fail(diag, error.PayloadTooLarge, "canvas payload exceeds the size limit"),
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => fail(diag, error.InvalidCanvas, "canvas value isn't valid deflate data"),
    };
}

/// The canvas → a `canvas:` value. Text nodes should carry ranges (a text
/// node without one is written with its text inline).
pub fn encode(a: Allocator, c: *const Canvas) Error![]u8 {
    const json = try writeJson(a, c, .payload, .{});
    const z = deflate(a, json) catch return error.OutOfMemory;
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try a.alloc(u8, prefix.len + enc.calcSize(z.len));
    @memcpy(out[0..prefix.len], prefix);
    _ = enc.encode(out[prefix.len..], z);
    return out;
}

// ------------------------------------------------------------- JSON read

fn fail(diag: *Diagnostic, err: Error, msg: []const u8) Error {
    diag.msg = msg;
    return err;
}

fn failf(a: Allocator, diag: *Diagnostic, comptime fmt: []const u8, args: anytype) Error {
    diag.msg = std.fmt.allocPrint(a, fmt, args) catch return error.OutOfMemory;
    return error.InvalidCanvas;
}

const J = std.json.Value;

/// JSON → canvas. `.payload` requires `"v"` (and checks it); `.json_canvas`
/// keeps `v`/`hash` as unknown keys, like any other.
pub fn parseJson(a: Allocator, json: []const u8, mode: Mode, diag: *Diagnostic) Error!Canvas {
    const root = std.json.parseFromSliceLeaky(J, a, json, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failf(a, diag, "canvas JSON is malformed ({s})", .{@errorName(e)}),
    };
    if (root != .object) return fail(diag, error.InvalidCanvas, "canvas JSON isn't an object");
    var c: Canvas = .{};
    var extra: std.ArrayList(Field) = .empty;
    var nodes_v: ?J = null;
    var edges_v: ?J = null;
    var have_v = false;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, k, "nodes")) {
            nodes_v = v;
        } else if (std.mem.eql(u8, k, "edges")) {
            edges_v = v;
        } else if (mode == .payload and std.mem.eql(u8, k, "v")) {
            if (v != .integer or v.integer < 1) return fail(diag, error.InvalidCanvas, "\"v\" must be a positive integer");
            if (v.integer != version) {
                diag.msg = try std.fmt.allocPrint(a, "canvas version {d} isn't supported (this is version {d})", .{ v.integer, version });
                return error.UnsupportedVersion;
            }
            have_v = true;
        } else if (mode == .payload and std.mem.eql(u8, k, "hash")) {
            if (v != .string or v.string.len != hash_len) return fail(diag, error.InvalidCanvas, "\"hash\" must be 16 hex digits");
            c.hash = v.string[0..hash_len].*;
        } else try extra.append(a, .{ .key = k, .json = try rawJson(a, v) });
    }
    if (mode == .payload and !have_v) return fail(diag, error.InvalidCanvas, "canvas payload has no \"v\"");
    c.extra = extra.items;

    if (nodes_v) |nv| {
        if (nv != .array) return fail(diag, error.InvalidCanvas, "\"nodes\" isn't an array");
        c.nodes = try a.alloc(Node, nv.array.items.len);
        for (nv.array.items, 0..) |item, i| c.nodes[i] = try parseNode(a, item, i, mode, diag);
    }
    if (edges_v) |ev| {
        if (ev != .array) return fail(diag, error.InvalidCanvas, "\"edges\" isn't an array");
        c.edges = try a.alloc(Edge, ev.array.items.len);
        for (ev.array.items, 0..) |item, i| c.edges[i] = try parseEdge(a, item, i, diag);
    }
    try validate(a, &c, diag);
    return c;
}

/// Ids unique (among nodes, among edges), edges pointing at nodes that
/// exist, geometry finite.
pub fn validate(a: Allocator, c: *const Canvas, diag: *Diagnostic) Error!void {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    defer ids.deinit(a);
    for (c.nodes) |n| {
        if ((try ids.getOrPut(a, n.id)).found_existing) return failf(a, diag, "duplicate node id \"{s}\"", .{n.id});
        for ([_]f64{ n.x, n.y, n.width, n.height }) |f| if (!std.math.isFinite(f)) return failf(a, diag, "node \"{s}\": geometry isn't finite", .{n.id});
    }
    var eids: std.StringHashMapUnmanaged(void) = .empty;
    defer eids.deinit(a);
    for (c.edges) |e| {
        if ((try eids.getOrPut(a, e.id)).found_existing) return failf(a, diag, "duplicate edge id \"{s}\"", .{e.id});
        if (!ids.contains(e.from_node)) return failf(a, diag, "edge \"{s}\": no node \"{s}\"", .{ e.id, e.from_node });
        if (!ids.contains(e.to_node)) return failf(a, diag, "edge \"{s}\": no node \"{s}\"", .{ e.id, e.to_node });
    }
}

fn rawJson(a: Allocator, v: J) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

fn str(a: Allocator, diag: *Diagnostic, what: []const u8, i: usize, key: []const u8, v: J) Error![]const u8 {
    if (v != .string) return failf(a, diag, "{s} {d}: \"{s}\" isn't a string", .{ what, i, key });
    return v.string;
}

fn num(a: Allocator, diag: *Diagnostic, i: usize, key: []const u8, v: J) Error!f64 {
    const f: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.inf(f64),
        else => return failf(a, diag, "node {d}: \"{s}\" isn't a number", .{ i, key }),
    };
    if (!std.math.isFinite(f)) return failf(a, diag, "node {d}: \"{s}\" isn't finite", .{ i, key });
    return f;
}

fn enumOf(comptime E: type, a: Allocator, diag: *Diagnostic, what: []const u8, i: usize, key: []const u8, v: J) Error!E {
    const s = try str(a, diag, what, i, key, v);
    return std.meta.stringToEnum(E, s) orelse return failf(a, diag, "{s} {d}: \"{s}\" can't be \"{s}\"", .{ what, i, key, s });
}

fn parseNode(a: Allocator, v: J, i: usize, mode: Mode, diag: *Diagnostic) Error!Node {
    if (v != .object) return failf(a, diag, "node {d} isn't an object", .{i});
    var n: Node = .{ .id = "" };
    var have = struct { id: bool = false, type: bool = false, x: bool = false, y: bool = false, w: bool = false, h: bool = false }{};
    var extra: std.ArrayList(Field) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const x = kv.value_ptr.*;
        const key = std.meta.stringToEnum(NodeKey, k) orelse {
            try extra.append(a, .{ .key = k, .json = try rawJson(a, x) });
            continue;
        };
        switch (key) {
            .id => {
                n.id = try str(a, diag, "node", i, k, x);
                have.id = true;
            },
            .type => {
                n.type_name = try str(a, diag, "node", i, k, x);
                n.type = std.meta.stringToEnum(NodeType, n.type_name) orelse .other;
                have.type = true;
            },
            .x => {
                n.x = try num(a, diag, i, k, x);
                have.x = true;
            },
            .y => {
                n.y = try num(a, diag, i, k, x);
                have.y = true;
            },
            .width => {
                n.width = try num(a, diag, i, k, x);
                have.w = true;
            },
            .height => {
                n.height = try num(a, diag, i, k, x);
                have.h = true;
            },
            .color => n.color = try str(a, diag, "node", i, k, x),
            .text => n.text = try str(a, diag, "node", i, k, x),
            .range => {
                if (mode != .payload) {
                    try extra.append(a, .{ .key = k, .json = try rawJson(a, x) });
                    continue;
                }
                if (x != .array or x.array.items.len != 2) return failf(a, diag, "node {d}: \"range\" isn't [start, length]", .{i});
                var r: [2]u32 = undefined;
                for (x.array.items, 0..) |e, j| {
                    if (e != .integer or e.integer < 0 or e.integer > std.math.maxInt(u32)) return failf(a, diag, "node {d}: \"range\" isn't [start, length]", .{i});
                    r[j] = @intCast(e.integer);
                }
                n.range = .{ .start = r[0], .len = r[1] };
            },
            .file => n.file = try str(a, diag, "node", i, k, x),
            .subpath => n.subpath = try str(a, diag, "node", i, k, x),
            .url => n.url = try str(a, diag, "node", i, k, x),
            .label => n.label = try str(a, diag, "node", i, k, x),
            .background => n.background = try str(a, diag, "node", i, k, x),
            .backgroundStyle => n.background_style = try enumOf(BackgroundStyle, a, diag, "node", i, k, x),
        }
    }
    if (!have.id) return failf(a, diag, "node {d} has no \"id\"", .{i});
    if (!have.type) return failf(a, diag, "node \"{s}\" has no \"type\"", .{n.id});
    if (!(have.x and have.y and have.w and have.h)) return failf(a, diag, "node \"{s}\" needs x, y, width and height", .{n.id});
    switch (n.type) {
        .text => if (n.text == null and n.range == null) {
            if (mode == .payload) return failf(a, diag, "text node \"{s}\" has no \"range\"", .{n.id});
            n.text = "";
        },
        .file => if (n.file == null) return failf(a, diag, "file node \"{s}\" has no \"file\"", .{n.id}),
        .link => if (n.url == null) return failf(a, diag, "link node \"{s}\" has no \"url\"", .{n.id}),
        .group, .other => {},
    }
    n.extra = extra.items;
    return n;
}

fn parseEdge(a: Allocator, v: J, i: usize, diag: *Diagnostic) Error!Edge {
    if (v != .object) return failf(a, diag, "edge {d} isn't an object", .{i});
    var e: Edge = .{ .id = "", .from_node = "", .to_node = "" };
    var have = struct { id: bool = false, from: bool = false, to: bool = false }{};
    var extra: std.ArrayList(Field) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const x = kv.value_ptr.*;
        const K = enum { id, fromNode, toNode, fromSide, toSide, fromEnd, toEnd, color, label };
        const key = std.meta.stringToEnum(K, k) orelse {
            try extra.append(a, .{ .key = k, .json = try rawJson(a, x) });
            continue;
        };
        switch (key) {
            .id => {
                e.id = try str(a, diag, "edge", i, k, x);
                have.id = true;
            },
            .fromNode => {
                e.from_node = try str(a, diag, "edge", i, k, x);
                have.from = true;
            },
            .toNode => {
                e.to_node = try str(a, diag, "edge", i, k, x);
                have.to = true;
            },
            .fromSide => e.from_side = try enumOf(Side, a, diag, "edge", i, k, x),
            .toSide => e.to_side = try enumOf(Side, a, diag, "edge", i, k, x),
            .fromEnd => e.from_end = try enumOf(End, a, diag, "edge", i, k, x),
            .toEnd => e.to_end = try enumOf(End, a, diag, "edge", i, k, x),
            .color => e.color = try str(a, diag, "edge", i, k, x),
            .label => e.label = try str(a, diag, "edge", i, k, x),
        }
    }
    if (!(have.id and have.from and have.to)) return failf(a, diag, "edge {d} needs id, fromNode and toNode", .{i});
    e.extra = extra.items;
    return e;
}

// ------------------------------------------------------------ JSON write

pub const WriteOptions = struct {
    /// One node or edge per line, tab-indented (how Obsidian writes .canvas).
    pretty: bool = false,
};

/// Canvas → JSON. Keys in a fixed order (id, type, geometry, color, the
/// type's fields, unknown keys), so output is deterministic.
pub fn writeJson(a: Allocator, c: *const Canvas, mode: Mode, opts: WriteOptions) Allocator.Error![]u8 {
    var w: W = .{ .a = a };
    const nl: []const u8 = if (opts.pretty) "\n\t" else "";
    const item_sep: []const u8 = if (opts.pretty) ",\n\t\t" else ",";
    try w.raw("{");
    var first = true;
    if (mode == .payload) {
        try w.print("\"v\":{d}", .{c.version});
        if (c.hash) |h| try w.print(",\"hash\":\"{s}\"", .{&h});
        first = false;
    }
    try w.raw(if (first) "" else ",");
    try w.raw(nl);
    try w.raw("\"nodes\":[");
    for (c.nodes, 0..) |n, i| {
        try w.raw(if (i == 0) (if (opts.pretty) "\n\t\t" else "") else item_sep);
        try writeNode(&w, n, mode);
    }
    if (opts.pretty and c.nodes.len > 0) try w.raw(nl);
    try w.raw("],");
    try w.raw(nl);
    try w.raw("\"edges\":[");
    for (c.edges, 0..) |e, i| {
        try w.raw(if (i == 0) (if (opts.pretty) "\n\t\t" else "") else item_sep);
        try writeEdge(&w, e);
    }
    if (opts.pretty and c.edges.len > 0) try w.raw(nl);
    try w.raw("]");
    for (c.extra) |f| {
        try w.raw(",");
        try w.raw(nl);
        try w.field(f);
    }
    try w.raw(if (opts.pretty) "\n}\n" else "}");
    return w.out.items;
}

fn writeNode(w: *W, n: Node, mode: Mode) !void {
    try w.raw("{\"id\":");
    try w.string(n.id);
    try w.raw(",\"type\":");
    try w.string(if (n.type == .other) n.type_name else @tagName(n.type));
    try w.num("x", n.x);
    try w.num("y", n.y);
    try w.num("width", n.width);
    try w.num("height", n.height);
    try w.optStr("color", n.color);
    if (mode == .payload and n.range != null) {
        try w.print(",\"range\":[{d},{d}]", .{ n.range.?.start, n.range.?.len });
    } else if (n.text) |t| {
        try w.optStr("text", t);
    } else if (n.type == .text) try w.raw(",\"text\":\"\"");
    try w.optStr("file", n.file);
    try w.optStr("subpath", n.subpath);
    try w.optStr("url", n.url);
    try w.optStr("label", n.label);
    try w.optStr("background", n.background);
    if (n.background_style) |s| try w.optStr("backgroundStyle", @tagName(s));
    for (n.extra) |f| {
        try w.raw(",");
        try w.field(f);
    }
    try w.raw("}");
}

fn writeEdge(w: *W, e: Edge) !void {
    try w.raw("{\"id\":");
    try w.string(e.id);
    try w.optStr("fromNode", e.from_node);
    if (e.from_side) |s| try w.optStr("fromSide", @tagName(s));
    if (e.from_end) |s| try w.optStr("fromEnd", @tagName(s));
    try w.optStr("toNode", e.to_node);
    if (e.to_side) |s| try w.optStr("toSide", @tagName(s));
    if (e.to_end) |s| try w.optStr("toEnd", @tagName(s));
    try w.optStr("color", e.color);
    try w.optStr("label", e.label);
    for (e.extra) |f| {
        try w.raw(",");
        try w.field(f);
    }
    try w.raw("}");
}

const W = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn raw(w: *W, s: []const u8) !void {
        try w.out.appendSlice(w.a, s);
    }

    fn print(w: *W, comptime fmt: []const u8, args: anytype) !void {
        try w.out.print(w.a, fmt, args);
    }

    fn optStr(w: *W, key: []const u8, v: ?[]const u8) !void {
        const s = v orelse return;
        try w.print(",\"{s}\":", .{key});
        try w.string(s);
    }

    fn field(w: *W, f: Field) !void {
        try w.string(f.key);
        try w.raw(":");
        try w.raw(f.json);
    }

    /// Integral values as integers (JSON Canvas geometry is integer pixels);
    /// anything else as the shortest decimal that reads back exactly.
    fn num(w: *W, key: []const u8, f: f64) !void {
        if (@trunc(f) == f and @abs(f) < 9007199254740992.0) {
            try w.print(",\"{s}\":{d}", .{ key, @as(i64, @intFromFloat(f)) });
        } else try w.print(",\"{s}\":{d}", .{ key, f });
    }

    fn string(w: *W, s: []const u8) !void {
        try w.out.append(w.a, '"');
        for (s) |c| switch (c) {
            '"' => try w.raw("\\\""),
            '\\' => try w.raw("\\\\"),
            '\n' => try w.raw("\\n"),
            '\r' => try w.raw("\\r"),
            '\t' => try w.raw("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.out.append(w.a, c),
        };
        try w.out.append(w.a, '"');
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "canvas format: payload JSON round-trips, unknown keys kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const json =
        \\{"v":1,"hash":"0123456789abcdef","nodes":[
        \\{"id":"a1","type":"text","x":100,"y":-20,"width":320,"height":180.5,"color":"2","range":[0,20],"custom":{"k":[1,true,null]}},
        \\{"id":"f","type":"file","x":0,"y":0,"width":1,"height":1,"file":"img/p.png","subpath":"#h"},
        \\{"id":"l","type":"link","x":0,"y":0,"width":1,"height":1,"url":"https://x.io"},
        \\{"id":"g","type":"group","x":0,"y":0,"width":1,"height":1,"label":"G","background":"bg.png","backgroundStyle":"ratio"},
        \\{"id":"o","type":"sticky","x":0,"y":0,"width":1,"height":1,"text":"inline"}],
        \\"edges":[{"id":"e1","fromNode":"a1","fromSide":"right","toNode":"f","toSide":"left","toEnd":"arrow","label":"to \"f\""}],
        \\"meta":"kept"}
    ;
    const c = try parseJson(a, json, .payload, &diag);
    try testing.expectEqual(@as(usize, 5), c.nodes.len);
    try testing.expectEqualStrings("0123456789abcdef", &c.hash.?);
    try testing.expectEqual(Range{ .start = 0, .len = 20 }, c.nodes[0].range.?);
    try testing.expectEqual(@as(f64, 180.5), c.nodes[0].height);
    try testing.expectEqualStrings("{\"k\":[1,true,null]}", c.nodes[0].extra[0].json);
    try testing.expectEqual(NodeType.other, c.nodes[4].type);
    try testing.expectEqualStrings("sticky", c.nodes[4].type_name);
    try testing.expectEqual(BackgroundStyle.ratio, c.nodes[3].background_style.?);
    try testing.expectEqual(Side.right, c.edges[0].from_side.?);
    try testing.expectEqual(End.arrow, c.edges[0].to_end.?);
    try testing.expectEqualStrings("meta", c.extra[0].key);

    const out = try writeJson(a, &c, .payload, .{});
    const c2 = try parseJson(a, out, .payload, &diag);
    const out2 = try writeJson(a, &c2, .payload, .{});
    try testing.expectEqualStrings(out, out2);
    try testing.expect(std.mem.indexOf(u8, out, "\"height\":180.5") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"x\":100,") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"label\":\"to \\\"f\\\"\"") != null);
}

test "canvas format: jc1 encode/decode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    var nodes = [_]Node{
        .{ .id = "a1", .x = 100, .y = 200, .width = 320, .height = 180, .range = .{ .start = 0, .len = 20 } },
        .{ .id = "b2", .x = 500, .y = 200, .width = 320, .height = 180, .range = .{ .start = 22, .len = 21 } },
    };
    var edges = [_]Edge{.{ .id = "e1", .from_node = "a1", .to_node = "b2" }};
    const c: Canvas = .{ .hash = bodyHash("x"), .nodes = &nodes, .edges = &edges };
    const v = try encode(a, &c);
    try testing.expect(std.mem.startsWith(u8, v, "jc1."));
    for (v[4..]) |ch| try testing.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_');
    // whitespace (a wrapped YAML block) is ignored
    var wrapped: std.ArrayList(u8) = .empty;
    for (v, 0..) |ch, i| {
        if (i > 0 and i % 10 == 0) try wrapped.appendSlice(a, "\n  ");
        try wrapped.append(a, ch);
    }
    const d = try decode(a, wrapped.items, .{}, &diag);
    try testing.expectEqual(@as(usize, 2), d.nodes.len);
    try testing.expectEqualStrings("b2", d.nodes[1].id);
    try testing.expectEqual(Range{ .start = 22, .len = 21 }, d.nodes[1].range.?);
    try testing.expectEqualStrings(&c.hash.?, &d.hash.?);
    try testing.expectEqualStrings("a1", d.edges[0].from_node);
}

test "canvas format: bad input is an error, not a crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    try testing.expectError(error.UnsupportedCodec, decode(a, "gz1_abc", .{}, &diag));
    try testing.expectError(error.InvalidCanvas, decode(a, "jc1.!!!", .{}, &diag));
    try testing.expectError(error.InvalidCanvas, decode(a, "jc1.AAAA", .{}, &diag));
    const bad = [_][]const u8{
        "[]",
        "{\"nodes\":[]}", // no v
        "{\"v\":1,\"nodes\":[{\"id\":\"a\",\"type\":\"text\",\"x\":0,\"y\":0,\"width\":1,\"height\":1}]}", // no range
        "{\"v\":1,\"nodes\":[{\"id\":\"a\",\"type\":\"text\",\"x\":0,\"y\":0,\"width\":1,\"range\":[0,1]}]}", // no height
        "{\"v\":1,\"nodes\":[{\"id\":\"a\",\"type\":\"text\",\"x\":0,\"y\":0,\"width\":1,\"height\":1,\"range\":[-1,1]}]}",
        "{\"v\":1,\"nodes\":[{\"id\":\"a\",\"type\":\"file\",\"x\":0,\"y\":0,\"width\":1,\"height\":1}]}", // no file
        "{\"v\":1,\"nodes\":[],\"edges\":[{\"id\":\"e\",\"fromNode\":\"a\",\"toNode\":\"b\"}]}", // dangling
        "{\"v\":1,\"nodes\":[{\"id\":\"a\",\"type\":\"link\",\"url\":\"u\",\"x\":0,\"y\":0,\"width\":1,\"height\":1},{\"id\":\"a\",\"type\":\"link\",\"url\":\"u\",\"x\":0,\"y\":0,\"width\":1,\"height\":1}]}", // dup id
        "{\"v\":1,\"v\":1}", // dup key
        "{\"v\":1,\"edges\":[{\"id\":\"e\",\"fromNode\":\"a\",\"toNode\":\"a\",\"toSide\":\"up\"}]}",
    };
    for (bad) |j| try testing.expectError(error.InvalidCanvas, parseJson(a, j, .payload, &diag));
    try testing.expectError(error.UnsupportedVersion, parseJson(a, "{\"v\":2}", .payload, &diag));
}

test "canvas format: decode is capped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, ' ');
    const z = try deflate(a, big);
    const enc = std.base64.url_safe_no_pad.Encoder;
    const v = try std.mem.concat(a, u8, &.{ prefix, try a.dupe(u8, enc.encode(try a.alloc(u8, enc.calcSize(z.len)), z)) });
    try testing.expectError(error.PayloadTooLarge, decode(a, v, .{ .max_payload = 1 << 16 }, &diag));
}
