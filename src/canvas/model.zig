//! A live canvas: what a canvas editor holds between load and save.
//!
//! Nodes (z-order, bottom first) and edges, with every string owned by the
//! model, and one `zmd.Document` per text node: a keystroke in a card is an
//! edit on that card's document, re-parsed incrementally like any zmd
//! document (`Document.edit` → `Change`). Nothing is serialized until
//! `save`, so moving or editing a card never touches byte offsets.
//!
//!   const m = try Model.load(gpa, file_bytes, .all, .{}, &diag);
//!   defer m.destroy();
//!   _ = try m.doc(i).?.edit(at, del, "typed");
//!   m.setRect(i, 10, 20, 300, 200);
//!   const saved = try m.save(arena, .{}, &diag);   // saved.bytes: the .md file

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("format.zig");
const file = @import("file.zig");
const jsoncanvas = @import("jsoncanvas.zig");
const Document = @import("../parser.zig").Document;
const Options = @import("../node.zig").Options;
const Change = @import("../incremental.zig").Change;

pub const Error = file.Error || error{ DuplicateId, NoSuchNode, InvalidGeometry };

pub const Model = struct {
    gpa: Allocator,
    /// Dialect of the text nodes' documents (frontmatter always off).
    opts: Options,
    nodes: std.ArrayList(Entry) = .empty,
    edges: std.ArrayList(format.Edge) = .empty,
    /// Unknown top-level keys of the layout, kept for the next save.
    extra: []format.Field = &.{},
    /// The loaded file's frontmatter (kept, line for line, on save).
    frontmatter: []u8 = &.{},

    pub const Entry = struct {
        /// `text` is always null here: a text node's Markdown is `doc`.
        node: format.Node,
        doc: ?*Document = null,
    };

    pub fn create(gpa: Allocator, opts: Options) Allocator.Error!*Model {
        const m = try gpa.create(Model);
        m.* = .{ .gpa = gpa, .opts = docOpts(opts) };
        return m;
    }

    pub fn destroy(m: *Model) void {
        for (m.nodes.items) |*e| m.freeEntry(e);
        m.nodes.deinit(m.gpa);
        for (m.edges.items) |*e| m.freeEdge(e);
        m.edges.deinit(m.gpa);
        m.freeFields(m.extra);
        m.gpa.free(m.frontmatter);
        m.gpa.destroy(m);
    }

    /// A Markdown file → a live canvas. A file without a `canvas:` key
    /// opens as one text node holding its body.
    pub fn load(gpa: Allocator, bytes: []const u8, opts: Options, load_opts: file.LoadOptions, diag: *format.Diagnostic) Error!*Model {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const l = try file.load(a, bytes, load_opts, diag);
        const c = l.canvas orelse try jsoncanvas.single(a, l.body);
        const m = try fromCanvas(gpa, &c, opts, diag);
        errdefer m.destroy();
        if (l.split.frontmatter) |fm| m.frontmatter = try gpa.dupe(u8, fm.of(bytes));
        return m;
    }

    /// A `.canvas` (JSON Canvas) file → a live canvas.
    pub fn loadJsonCanvas(gpa: Allocator, json: []const u8, opts: Options, diag: *format.Diagnostic) Error!*Model {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const c = try jsoncanvas.parse(arena.allocator(), json, diag);
        return fromCanvas(gpa, &c, opts, diag);
    }

    /// A canvas (text nodes' Markdown in `text`) → a live canvas; copies.
    pub fn fromCanvas(gpa: Allocator, c: *const format.Canvas, opts: Options, diag: *format.Diagnostic) Error!*Model {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try format.validate(arena.allocator(), c, diag);
        const m = try create(gpa, opts);
        errdefer m.destroy();
        try m.nodes.ensureTotalCapacity(gpa, c.nodes.len);
        for (c.nodes) |n| _ = try m.addNode(n);
        try m.edges.ensureTotalCapacity(gpa, c.edges.len);
        for (c.edges) |e| _ = try m.addEdge(e);
        m.extra = try m.dupFields(c.extra);
        return m;
    }

    /// The canvas as it is now; text nodes' `text` = their documents'
    /// source (borrowed until the next edit). Strings are the model's.
    pub fn snapshot(m: *const Model, a: Allocator) Allocator.Error!format.Canvas {
        const nodes = try a.alloc(format.Node, m.nodes.items.len);
        for (m.nodes.items, nodes) |e, *n| {
            n.* = e.node;
            if (e.doc) |d| n.text = d.src.items;
        }
        return .{ .nodes = nodes, .edges = try a.dupe(format.Edge, m.edges.items), .extra = m.extra };
    }

    pub const SaveOptions = struct {
        order: ?[]const u32 = null,
        wrap: u32 = 0,
    };

    /// The canvas as a Markdown file (in `a`), over the loaded file's
    /// frontmatter.
    pub fn save(m: *const Model, a: Allocator, opts: SaveOptions, diag: *format.Diagnostic) file.Error!file.Saved {
        var c = try m.snapshot(a);
        return file.save(a, &c, .{
            .file = if (m.frontmatter.len > 0) m.frontmatter else null,
            .order = opts.order,
            .parse = m.opts,
            .wrap = opts.wrap,
        }, diag);
    }

    /// The canvas as a `.canvas` (JSON Canvas) file, in `a`.
    pub fn toJsonCanvas(m: *const Model, a: Allocator) Allocator.Error![]u8 {
        const c = try m.snapshot(a);
        return jsoncanvas.write(a, &c, .{ .pretty = true });
    }

    /// Re-parse every text node with another dialect.
    pub fn setOptions(m: *Model, opts: Options) Error!void {
        m.opts = docOpts(opts);
        for (m.nodes.items) |e| if (e.doc) |d| {
            _ = d.setOptions(m.opts) catch |err| return docErr(err);
        };
    }

    // ---- nodes ----

    pub fn nodeCount(m: *const Model) usize {
        return m.nodes.items.len;
    }

    pub fn node(m: *const Model, i: usize) *const format.Node {
        return &m.nodes.items[i].node;
    }

    /// A text node's document (null for other types). Edit it directly:
    /// its source is the node's Markdown.
    pub fn doc(m: *const Model, i: usize) ?*Document {
        return m.nodes.items[i].doc;
    }

    /// A text node's Markdown ("" for other types).
    pub fn text(m: *const Model, i: usize) []const u8 {
        return if (m.nodes.items[i].doc) |d| d.src.items else "";
    }

    pub fn findNode(m: *const Model, id: []const u8) ?usize {
        for (m.nodes.items, 0..) |e, i| if (std.mem.eql(u8, e.node.id, id)) return i;
        return null;
    }

    /// Add a node on top (last in z-order) and return its index. Strings
    /// are copied; a text node's document starts as `spec.text`.
    pub fn addNode(m: *Model, spec: format.Node) Error!usize {
        if (m.findNode(spec.id) != null) return error.DuplicateId;
        try checkRect(spec.x, spec.y, spec.width, spec.height);
        try m.nodes.ensureUnusedCapacity(m.gpa, 1);
        var e: Entry = .{ .node = undefined };
        e.node = try m.dupNode(spec);
        errdefer m.freeEntry(&e);
        e.node.extra = try m.dupFields(spec.extra);
        if (spec.type == .text) e.doc = try newDoc(m.gpa, spec.text orelse "", m.opts);
        m.nodes.appendAssumeCapacity(e);
        return m.nodes.items.len - 1;
    }

    /// Remove a node and the edges attached to it.
    pub fn removeNode(m: *Model, i: usize) void {
        const id = m.nodes.items[i].node.id;
        var k = m.edges.items.len;
        while (k > 0) {
            k -= 1;
            const e = m.edges.items[k];
            if (std.mem.eql(u8, e.from_node, id) or std.mem.eql(u8, e.to_node, id)) m.removeEdge(k);
        }
        var e = m.nodes.orderedRemove(i);
        m.freeEntry(&e);
    }

    /// Replace a node's fields (all but its text and unknown keys, which
    /// stay). A new id renames it in edges too; changing the type to or
    /// from text creates or drops the document (seeded with `spec.text`).
    pub fn setNode(m: *Model, i: usize, spec: format.Node) Error!void {
        const e = &m.nodes.items[i];
        if (!std.mem.eql(u8, e.node.id, spec.id) and m.findNode(spec.id) != null) return error.DuplicateId;
        try checkRect(spec.x, spec.y, spec.width, spec.height);
        var n = try m.dupNode(spec);
        errdefer m.freeNodeStrings(&n);
        if (spec.type == .text and e.doc == null) {
            e.doc = try newDoc(m.gpa, spec.text orelse "", m.opts);
        } else if (spec.type != .text and e.doc != null) {
            e.doc.?.destroy();
            e.doc = null;
        }
        for (m.edges.items) |*ed| {
            if (std.mem.eql(u8, ed.from_node, e.node.id)) try m.replaceStr(&ed.from_node, n.id);
            if (std.mem.eql(u8, ed.to_node, e.node.id)) try m.replaceStr(&ed.to_node, n.id);
        }
        n.extra = e.node.extra;
        m.freeNodeStrings(&e.node);
        e.node = n;
    }

    pub fn setRect(m: *Model, i: usize, x: f64, y: f64, width: f64, height: f64) Error!void {
        try checkRect(x, y, width, height);
        const n = &m.nodes.items[i].node;
        n.x = x;
        n.y = y;
        n.width = width;
        n.height = height;
    }

    /// Set node `i`'s color (a preset "1"–"6" or a hex color, as JSON Canvas
    /// has it), or remove it with null or "".
    pub fn setColor(m: *Model, i: usize, color: ?[]const u8) Allocator.Error!void {
        const n = &m.nodes.items[i].node;
        const c = color orelse "";
        const new: ?[]const u8 = if (c.len == 0) null else try m.gpa.dupe(u8, c);
        m.freeStr(n.color);
        n.color = new;
    }

    /// Set an extension key on node `i` (one an application adds to JSON
    /// Canvas, `"x-myapp": …`), or remove it with `json` null. `json` must
    /// be one JSON value; it is kept as given and written back verbatim.
    /// Keys the format defines are not extensions: `error.InvalidCanvas`.
    pub fn setExtra(m: *Model, i: usize, key: []const u8, json: ?[]const u8) Error!void {
        if (format.isNodeKey(key)) return error.InvalidCanvas;
        if (json) |j| if (!(std.json.validate(m.gpa, j) catch return error.OutOfMemory)) return error.InvalidCanvas;
        const n = &m.nodes.items[i].node;
        const old = n.extra;
        var at: ?usize = null;
        for (old, 0..) |f, k| if (std.mem.eql(u8, f.key, key)) {
            at = k;
            break;
        };
        const j = json orelse {
            const k = at orelse return;
            const out = try m.gpa.alloc(format.Field, old.len - 1);
            @memcpy(out[0..k], old[0..k]);
            @memcpy(out[k..], old[k + 1 ..]);
            m.gpa.free(old[k].key);
            m.gpa.free(old[k].json);
            m.gpa.free(old);
            n.extra = out;
            return;
        };
        const jd = try m.gpa.dupe(u8, j);
        if (at) |k| {
            m.gpa.free(old[k].json);
            @constCast(old)[k].json = jd; // owned: dupFields allocated it
            return;
        }
        errdefer m.gpa.free(jd);
        const kd = try m.gpa.dupe(u8, key);
        errdefer m.gpa.free(kd);
        const out = try m.gpa.alloc(format.Field, old.len + 1);
        @memcpy(out[0..old.len], old);
        out[old.len] = .{ .key = kd, .json = jd };
        m.gpa.free(old);
        n.extra = out;
    }

    /// Replace a text node's Markdown.
    pub fn setText(m: *Model, i: usize, t: []const u8) Error!Change {
        const d = m.doc(i) orelse return error.NoSuchNode;
        return d.setText(t) catch |err| docErr(err);
    }

    /// Edit a text node's Markdown (UTF-8 offsets into it).
    pub fn editText(m: *Model, i: usize, off: usize, del: usize, ins: []const u8) Error!Change {
        const d = m.doc(i) orelse return error.NoSuchNode;
        return d.edit(off, del, ins) catch |err| docErr(err);
    }

    /// Move node `i` to z-position `to` (0 = bottom).
    pub fn moveNode(m: *Model, i: usize, to: usize) void {
        const t = @min(to, m.nodes.items.len - 1);
        const e = m.nodes.orderedRemove(i);
        m.nodes.insertAssumeCapacity(t, e);
    }

    // ---- edges ----

    pub fn edgeCount(m: *const Model) usize {
        return m.edges.items.len;
    }

    pub fn edge(m: *const Model, i: usize) *const format.Edge {
        return &m.edges.items[i];
    }

    pub fn findEdge(m: *const Model, id: []const u8) ?usize {
        for (m.edges.items, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) return i;
        return null;
    }

    /// Add an edge between existing nodes and return its index.
    pub fn addEdge(m: *Model, spec: format.Edge) Error!usize {
        if (m.findEdge(spec.id) != null) return error.DuplicateId;
        if (m.findNode(spec.from_node) == null or m.findNode(spec.to_node) == null) return error.NoSuchNode;
        try m.edges.ensureUnusedCapacity(m.gpa, 1);
        var e = try m.dupEdge(spec);
        errdefer m.freeEdge(&e);
        e.extra = try m.dupFields(spec.extra);
        m.edges.appendAssumeCapacity(e);
        return m.edges.items.len - 1;
    }

    /// Replace an edge's fields (its unknown keys stay).
    pub fn setEdge(m: *Model, i: usize, spec: format.Edge) Error!void {
        const old = &m.edges.items[i];
        if (!std.mem.eql(u8, old.id, spec.id) and m.findEdge(spec.id) != null) return error.DuplicateId;
        if (m.findNode(spec.from_node) == null or m.findNode(spec.to_node) == null) return error.NoSuchNode;
        var e = try m.dupEdge(spec);
        e.extra = old.extra;
        old.extra = &.{};
        m.freeEdge(old);
        old.* = e;
    }

    pub fn removeEdge(m: *Model, i: usize) void {
        var e = m.edges.orderedRemove(i);
        m.freeEdge(&e);
    }

    // ---- memory ----

    fn dupStr(m: *Model, s: ?[]const u8) Allocator.Error!?[]const u8 {
        return if (s) |x| try m.gpa.dupe(u8, x) else null;
    }

    fn freeStr(m: *Model, s: ?[]const u8) void {
        if (s) |x| m.gpa.free(x);
    }

    fn replaceStr(m: *Model, slot: *[]const u8, s: []const u8) Allocator.Error!void {
        const new = try m.gpa.dupe(u8, s);
        m.gpa.free(slot.*);
        slot.* = new;
    }

    /// Copies of the node's strings; `text`, `range` and `extra` not kept.
    fn dupNode(m: *Model, s: format.Node) Allocator.Error!format.Node {
        var n: format.Node = s;
        n.text = null;
        n.range = null;
        n.extra = &.{};
        n.id = "";
        n.type_name = "";
        n.color = null;
        n.file = null;
        n.subpath = null;
        n.url = null;
        n.label = null;
        n.background = null;
        errdefer m.freeNodeStrings(&n);
        n.id = try m.gpa.dupe(u8, s.id);
        n.type_name = try m.gpa.dupe(u8, if (s.type == .other) s.type_name else @tagName(s.type));
        n.color = try m.dupStr(s.color);
        n.file = try m.dupStr(s.file);
        n.subpath = try m.dupStr(s.subpath);
        n.url = try m.dupStr(s.url);
        n.label = try m.dupStr(s.label);
        n.background = try m.dupStr(s.background);
        return n;
    }

    fn freeNodeStrings(m: *Model, n: *format.Node) void {
        m.gpa.free(n.id);
        m.gpa.free(n.type_name);
        inline for (.{ "color", "file", "subpath", "url", "label", "background" }) |f| m.freeStr(@field(n, f));
    }

    fn freeEntry(m: *Model, e: *Entry) void {
        m.freeNodeStrings(&e.node);
        m.freeFields(e.node.extra);
        if (e.doc) |d| d.destroy();
    }

    fn dupEdge(m: *Model, s: format.Edge) Allocator.Error!format.Edge {
        var e: format.Edge = s;
        e.extra = &.{};
        e.id = "";
        e.from_node = "";
        e.to_node = "";
        e.color = null;
        e.label = null;
        errdefer m.freeEdge(&e);
        e.id = try m.gpa.dupe(u8, s.id);
        e.from_node = try m.gpa.dupe(u8, s.from_node);
        e.to_node = try m.gpa.dupe(u8, s.to_node);
        e.color = try m.dupStr(s.color);
        e.label = try m.dupStr(s.label);
        return e;
    }

    fn freeEdge(m: *Model, e: *format.Edge) void {
        m.gpa.free(e.id);
        m.gpa.free(e.from_node);
        m.gpa.free(e.to_node);
        m.freeStr(e.color);
        m.freeStr(e.label);
        m.freeFields(e.extra);
    }

    fn dupFields(m: *Model, fs: []const format.Field) Allocator.Error![]format.Field {
        const out = try m.gpa.alloc(format.Field, fs.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |f| {
                m.gpa.free(f.key);
                m.gpa.free(f.json);
            }
            m.gpa.free(out);
        }
        for (fs, out) |f, *o| {
            const key = try m.gpa.dupe(u8, f.key);
            o.* = .{ .key = key, .json = m.gpa.dupe(u8, f.json) catch |e| {
                m.gpa.free(key);
                return e;
            } };
            done += 1;
        }
        return out;
    }

    fn freeFields(m: *Model, fs: []const format.Field) void {
        for (fs) |f| {
            m.gpa.free(f.key);
            m.gpa.free(f.json);
        }
        m.gpa.free(fs);
    }
};

fn docOpts(opts: Options) Options {
    var o = opts;
    o.frontmatter = false;
    return o;
}

fn newDoc(gpa: Allocator, t: []const u8, opts: Options) Error!*Document {
    return Document.create(gpa, t, opts) catch |err| docErr(err);
}

fn docErr(err: @import("../parser.zig").Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InputTooLarge => error.InputTooLarge,
    };
}

fn checkRect(x: f64, y: f64, w: f64, h: f64) Error!void {
    for ([_]f64{ x, y, w, h }) |f| if (!std.math.isFinite(f)) return error.InvalidGeometry;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "canvas model: load, edit, move, save, reload" {
    const gpa = testing.allocator;
    var diag: format.Diagnostic = .{};
    const m = try Model.create(gpa, .all);
    defer m.destroy();
    const a = try m.addNode(.{ .id = "a", .x = 0, .y = 0, .width = 300, .height = 200, .text = "# Alpha\n\n- one" });
    const b = try m.addNode(.{ .id = "b", .x = 400, .y = 0, .width = 300, .height = 200, .text = "- two" });
    _ = try m.addNode(.{ .id = "g", .type = .group, .x = -10, .y = -10, .width = 800, .height = 300, .label = "Group" });
    _ = try m.addEdge(.{ .id = "e", .from_node = "a", .to_node = "b", .to_end = .arrow });
    try testing.expectError(error.DuplicateId, m.addNode(.{ .id = "a", .type = .group }));
    try testing.expectError(error.NoSuchNode, m.addEdge(.{ .id = "e2", .from_node = "a", .to_node = "zz" }));

    // typing in a card is an incremental edit of its document
    _ = try m.editText(a, m.text(a).len, 0, "\n- three");
    try testing.expectEqualStrings("# Alpha\n\n- one\n- three", m.text(a));
    try m.setRect(b, 500, 50, 300, 200);
    m.moveNode(2, 0); // group to the bottom
    try testing.expectEqualStrings("g", m.node(0).id);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const saved = try m.save(arena.allocator(), .{}, &diag);
    const m2 = try Model.load(gpa, saved.bytes, .all, .{}, &diag);
    defer m2.destroy();
    try testing.expectEqual(@as(usize, 3), m2.nodeCount());
    try testing.expectEqualStrings("g", m2.node(0).id);
    const a2 = m2.findNode("a").?;
    try testing.expectEqualStrings("# Alpha\n\n- one\n- three", m2.text(a2));
    try testing.expectEqual(@as(f64, 500), m2.node(m2.findNode("b").?).x);
    try testing.expectEqual(End.arrow, m2.edge(0).to_end.?);
    // the document parsed the card on its own: a heading and a list
    const d = m2.doc(a2).?;
    try testing.expectEqual(@import("../node.zig").Kind.heading, d.nodes.items[1].kind);
}

const End = format.End;

test "canvas model: rename, retype, remove" {
    const gpa = testing.allocator;
    const m = try Model.create(gpa, .gfm);
    defer m.destroy();
    _ = try m.addNode(.{ .id = "a", .text = "hi", .extra = &.{.{ .key = "k", .json = "1" }} });
    _ = try m.addNode(.{ .id = "b", .type = .link, .url = "https://x.io" });
    _ = try m.addEdge(.{ .id = "e", .from_node = "a", .to_node = "b", .label = "l" });
    var spec = m.node(0).*;
    spec.id = "a2";
    spec.color = "#ff0000";
    try m.setNode(0, spec);
    try testing.expectEqualStrings("a2", m.edge(0).from_node);
    try testing.expectEqualStrings("hi", m.text(0));
    try testing.expectEqualStrings("k", m.node(0).extra[0].key);
    // text → group drops the document
    spec = m.node(0).*;
    spec.type = .group;
    try m.setNode(0, spec);
    try testing.expect(m.doc(0) == null);
    var es = m.edge(0).*;
    es.label = "new";
    es.from_side = .bottom;
    try m.setEdge(0, es);
    try testing.expectEqualStrings("new", m.edge(0).label.?);
    try testing.expectError(error.InvalidGeometry, m.setRect(0, std.math.nan(f64), 0, 1, 1));
    m.removeNode(1); // takes the edge with it
    try testing.expectEqual(@as(usize, 0), m.edgeCount());
    try testing.expectEqual(@as(usize, 1), m.nodeCount());
}

test "canvas model: plain Markdown and JSON Canvas" {
    const gpa = testing.allocator;
    var diag: format.Diagnostic = .{};
    const m = try Model.load(gpa, "---\ntitle: T\n---\n# Doc\n", .all, .{}, &diag);
    defer m.destroy();
    try testing.expectEqual(@as(usize, 1), m.nodeCount());
    try testing.expectEqualStrings("# Doc\n", m.text(0));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const saved = try m.save(arena.allocator(), .{}, &diag);
    try testing.expect(std.mem.startsWith(u8, saved.bytes, "---\ntitle: T\ncanvas: jc1."));
    const json = try m.toJsonCanvas(arena.allocator());
    const m2 = try Model.loadJsonCanvas(gpa, json, .all, &diag);
    defer m2.destroy();
    try testing.expectEqualStrings("# Doc\n", m2.text(0));
}

test "canvas model: no leaks on failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: format.Diagnostic = .{};
    var nodes = [_]format.Node{
        .{ .id = "a", .text = "# A", .color = "1", .extra = &.{.{ .key = "k", .json = "[1]" }} },
        .{ .id = "b", .type = .file, .file = "f.png", .subpath = "#x" },
    };
    var edges = [_]format.Edge{.{ .id = "e", .from_node = "a", .to_node = "b", .label = "l" }};
    var c: format.Canvas = .{ .nodes = &nodes, .edges = &edges, .extra = &.{.{ .key = "z", .json = "2" }} };
    const bytes = (try file.save(arena.allocator(), &c, .{ .file = "---\nt: 1\n---\n" }, &diag)).bytes;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: Allocator, src: []const u8) !void {
            var d: format.Diagnostic = .{};
            const m = try Model.load(gpa, src, .gfm, .{}, &d);
            defer m.destroy();
            _ = try m.addNode(.{ .id = "x", .text = "t", .extra = &.{.{ .key = "k", .json = "1" }} });
            _ = try m.addEdge(.{ .id = "e2", .from_node = "x", .to_node = "a", .label = "l" });
            var spec = m.node(0).*;
            spec.id = "a2";
            try m.setNode(0, spec);
            m.removeNode(1);
        }
    }.f, .{bytes});
}

test "canvas model: color set, replaced, removed" {
    const run = struct {
        fn f(gpa: Allocator) !void {
            const m = try Model.create(gpa, .{});
            defer m.destroy();
            _ = try m.addNode(.{ .id = "a", .text = "hi" });
            try m.setColor(0, "4");
            try testing.expectEqualStrings("4", m.node(0).color.?);
            try m.setColor(0, "#ff8800");
            try testing.expectEqualStrings("#ff8800", m.node(0).color.?);
            try m.setColor(0, "");
            try testing.expect(m.node(0).color == null);
            try m.setColor(0, "2");
            try m.setColor(0, null);
            try testing.expect(m.node(0).color == null);
            try m.setColor(0, "1");
        }
    }.f;
    try run(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}

test "canvas model: extension keys set, replaced, removed; known keys refused" {
    const run = struct {
        fn f(gpa: Allocator) !void {
            const m = try Model.create(gpa, .{});
            defer m.destroy();
            _ = try m.addNode(.{ .id = "a", .text = "hi" });
            try m.setExtra(0, "scale", "1.5");
            try m.setExtra(0, "x-app", "{\"k\":[1,2]}");
            try m.setExtra(0, "scale", "2");
            try testing.expectEqual(@as(usize, 2), m.node(0).extra.len);
            try testing.expectEqualStrings("2", m.node(0).extra[0].json);
            try m.setExtra(0, "scale", null);
            try m.setExtra(0, "missing", null);
            try testing.expectEqual(@as(usize, 1), m.node(0).extra.len);
            try testing.expectEqualStrings("x-app", m.node(0).extra[0].key);
            // Refused (out of memory passes through for the failure sweep).
            for ([_][2][]const u8{ .{ "width", "3" }, .{ "k", "{nope" } }) |kv| {
                if (m.setExtra(0, kv[0], kv[1])) |_| return error.TestExpectedError else |e| if (e != error.InvalidCanvas) return e;
            }
        }
    }.f;
    try run(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}
