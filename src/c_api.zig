//! C ABI (include/zmd.h) — the surface Swift links against.
//!
//! Memory: the library allocates with the host's `malloc`/`free`, declared
//! here as externs rather than by linking libc, so the static library builds
//! for any Apple target without an SDK and resolves against the app's libc at
//! link time.
//!
//! Lifetimes: `zmd_doc_nodes` / `zmd_doc_text` return views into the document
//! that stay valid until the next mutating call on it (set_text, edit,
//! set_options) or `zmd_doc_free`. Strings from `zmd_doc_render_html` are
//! owned by the caller; release them with `zmd_free`.

const std = @import("std");
const zmd = @import("root.zig");

comptime {
    // Exports the zmd_tpl_* template engine API from the same library.
    if (@import("build_options").templates) _ = @import("template_c_api.zig");
}

extern fn malloc(size: usize) ?*anyopaque;
extern fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern fn free(ptr: ?*anyopaque) void;

/// malloc guarantees 16-byte alignment on Apple platforms; zmd never asks
/// for more.
const max_align = 16;

const host_vtable: std.mem.Allocator.VTable = .{
    .alloc = struct {
        fn f(_: *anyopaque, len: usize, a: std.mem.Alignment, _: usize) ?[*]u8 {
            std.debug.assert(a.toByteUnits() <= max_align);
            return @ptrCast(malloc(len));
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
            return new_len <= mem.len;
        }
    }.f,
    .remap = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
            return @ptrCast(realloc(mem.ptr, new_len));
        }
    }.f,
    .free = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, _: usize) void {
            free(mem.ptr);
        }
    }.f,
};

const host: std.mem.Allocator = .{ .ptr = undefined, .vtable = &host_vtable };

const Doc = zmd.Document;

pub const ZMD_OK: c_int = 0;
pub const ZMD_ENOMEM: c_int = -1;
pub const ZMD_ETOOBIG: c_int = -2;
pub const ZMD_EINVAL: c_int = -3;

fn code(err: zmd.Error) c_int {
    return switch (err) {
        error.OutOfMemory => ZMD_ENOMEM,
        error.InputTooLarge => ZMD_ETOOBIG,
    };
}

fn optsFrom(bits: u32) zmd.Options {
    return @bitCast(bits);
}

/// A new, empty document parsed with `options` (ZMD_OPT_* bits).
export fn zmd_doc_new(options: u32) ?*Doc {
    return Doc.create(host, "", optsFrom(options)) catch null;
}

export fn zmd_doc_free(doc: ?*Doc) void {
    if (doc) |d| d.destroy();
}

/// Replace the whole text and reparse.
export fn zmd_doc_set_text(doc: ?*Doc, utf8: ?[*]const u8, len: usize) c_int {
    const d = doc orelse return ZMD_EINVAL;
    const text: []const u8 = if (utf8) |p| p[0..len] else "";
    _ = d.setText(text) catch |e| return code(e);
    return ZMD_OK;
}

/// Replace `del_len` bytes at `off` with `ins`, then reparse. Clamped.
export fn zmd_doc_edit(doc: ?*Doc, off: usize, del_len: usize, ins: ?[*]const u8, ins_len: usize) c_int {
    const d = doc orelse return ZMD_EINVAL;
    const text: []const u8 = if (ins) |p| p[0..ins_len] else "";
    _ = d.edit(off, del_len, text) catch |e| return code(e);
    return ZMD_OK;
}

export fn zmd_doc_set_options(doc: ?*Doc, options: u32) c_int {
    const d = doc orelse return ZMD_EINVAL;
    _ = d.setOptions(optsFrom(options)) catch |e| return code(e);
    return ZMD_OK;
}

/// What the last set_text / edit / set_options re-parsed (see
/// src/incremental.zig for the contract).
export fn zmd_doc_last_change(doc: ?*const Doc, out: ?*zmd.Change) c_int {
    const d = doc orelse return ZMD_EINVAL;
    const o = out orelse return ZMD_EINVAL;
    o.* = d.last_change;
    return ZMD_OK;
}

export fn zmd_doc_nodes(doc: ?*const Doc, count: ?*usize) ?[*]const zmd.Node {
    const d = doc orelse return null;
    if (count) |c| c.* = d.nodes.items.len;
    return d.nodes.items.ptr;
}

export fn zmd_doc_text(doc: ?*const Doc, len: ?*usize) ?[*]const u8 {
    const d = doc orelse return null;
    if (len) |l| l.* = d.src.items.len;
    return d.src.items.ptr;
}

/// HTML for the current parse: NUL-terminated, caller frees with zmd_free.
export fn zmd_doc_render_html(doc: ?*Doc, len: ?*usize) ?[*:0]u8 {
    const d = doc orelse return null;
    var out: std.ArrayList(u8) = .empty;
    zmd.html.render(host, &out, d.src.items, d.nodes.items) catch {
        out.deinit(host);
        return null;
    };
    const s = out.toOwnedSliceSentinel(host, 0) catch {
        out.deinit(host);
        return null;
    };
    if (len) |l| l.* = s.len;
    return s.ptr;
}

export fn zmd_free(ptr: ?*anyopaque) void {
    free(ptr);
}

export fn zmd_version() [*:0]const u8 {
    return "zmd " ++ @import("build_options").version;
}

/// sizeof(ZmdNode), so bindings can assert they agree with the library.
export fn zmd_node_size() usize {
    return @sizeOf(zmd.Node);
}

/// Parse `utf8` (by default with the all-extensions preset) and resolve it (numbering, ids,
/// contents, labels, captions, table grids), returning the resolved document
/// as JSON (the zmd.exporters.json format). `config_yaml` is optional series
/// config that the frontmatter is merged over. `options` are ZMD_OPT_* bits;
/// 0 means ZMD_OPT_ALL. NUL-terminated, caller frees with zmd_free; NULL on
/// error (bad config YAML, out of memory).
export fn zmd_resolve_json(utf8: ?[*]const u8, len: usize, config_yaml: ?[*]const u8, config_len: usize, options: u32, out_len: ?*usize) ?[*:0]u8 {
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    const a = arena.allocator();
    const src: []const u8 = if (utf8) |p| p[0..len] else "";
    var config: zmd.yaml.Value = .{ .map = &.{} };
    if (config_yaml) |p| if (config_len > 0) {
        var diag: zmd.yaml.Diagnostic = .{};
        config = zmd.yaml.parse(a, p[0..config_len], &diag) catch return null;
    };
    const parse: zmd.Options = if (options == 0) .all else optsFrom(options);
    const d = zmd.doc.build(a, src, .{ .config = config, .parse = parse }) catch return null;
    const json = (zmd.exporters.json.render(a, &d, .{}) catch return null).bytes;
    const out = host.allocSentinel(u8, json.len, 0) catch return null;
    @memcpy(out, json);
    if (out_len) |l| l.* = json.len;
    return out.ptr;
}

/// Resolve a live document's current parse (no parsing again) and return it
/// as JSON, like zmd_resolve_json. The document's options are the dialect.
/// NUL-terminated, caller frees with zmd_free; NULL on error.
export fn zmd_doc_resolve_json(doc: ?*const Doc, config_yaml: ?[*]const u8, config_len: usize, out_len: ?*usize) ?[*:0]u8 {
    const dm = doc orelse return null;
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    const a = arena.allocator();
    var config: zmd.yaml.Value = .{ .map = &.{} };
    if (config_yaml) |p| if (config_len > 0) {
        var diag: zmd.yaml.Diagnostic = .{};
        config = zmd.yaml.parse(a, p[0..config_len], &diag) catch return null;
    };
    const d = zmd.doc.resolve(a, dm.src.items, dm.nodes.items, .{ .config = config, .parse = dm.opts }) catch return null;
    const json = (zmd.exporters.json.render(a, &d, .{}) catch return null).bytes;
    const out = host.allocSentinel(u8, json.len, 0) catch return null;
    @memcpy(out, json);
    if (out_len) |l| l.* = json.len;
    return out.ptr;
}

/// The contents of a live document's current parse, `{"toc": [...]}`: the
/// resolve passes run (numbering, notes, citations: everything the contents
/// depend on) but no body is exported. NUL-terminated, caller frees with
/// zmd_free; NULL on error.
export fn zmd_doc_toc_json(doc: ?*const Doc, config_yaml: ?[*]const u8, config_len: usize, out_len: ?*usize) ?[*:0]u8 {
    const dm = doc orelse return null;
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    const a = arena.allocator();
    var config: zmd.yaml.Value = .{ .map = &.{} };
    if (config_yaml) |p| if (config_len > 0) {
        var diag: zmd.yaml.Diagnostic = .{};
        config = zmd.yaml.parse(a, p[0..config_len], &diag) catch return null;
    };
    const d = zmd.doc.resolve(a, dm.src.items, dm.nodes.items, .{ .config = config, .parse = dm.opts }) catch return null;
    const json = zmd.exporters.json.renderToc(a, &d) catch return null;
    const out = host.allocSentinel(u8, json.len, 0) catch return null;
    @memcpy(out, json);
    if (out_len) |l| l.* = json.len;
    return out.ptr;
}

/// zmd_page_options: what a page carries besides the document (see zmd.h).
pub const PageOptions = extern struct {
    chrome: u32 = 0,
    slug: ?[*:0]const u8 = null,
    head: ?[*:0]const u8 = null,
    styles: ?[*]const ?[*:0]const u8 = null,
    styles_len: usize = 0,
    scripts: ?[*]const ?[*:0]const u8 = null,
    scripts_len: usize = 0,
};

fn cstr(p: ?[*:0]const u8) []const u8 {
    return if (p) |q| std.mem.span(q) else "";
}

fn cstrs(a: std.mem.Allocator, p: ?[*]const ?[*:0]const u8, n: usize) ![]const []const u8 {
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*o, k| o.* = cstr(if (p) |q| q[k] else null);
    return out;
}

/// Parse and resolve like zmd_resolve_json, then export the document as
/// vanilla, semantic HTML (zmd.exporters.html): the body alone, or a whole
/// page (head, title block from the front matter, body) when `page` asks
/// for one. Math is left as TeX (`<span class="math">`) for the page to
/// typeset. NUL-terminated, caller frees with zmd_free; NULL on error.
export fn zmd_resolve_html(utf8: ?[*]const u8, len: usize, config_yaml: ?[*]const u8, config_len: usize, options: u32, page: ?*const PageOptions, out_len: ?*usize) ?[*:0]u8 {
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    const a = arena.allocator();
    const src: []const u8 = if (utf8) |p| p[0..len] else "";
    var config: zmd.yaml.Value = .{ .map = &.{} };
    if (config_yaml) |p| if (config_len > 0) {
        var diag: zmd.yaml.Diagnostic = .{};
        config = zmd.yaml.parse(a, p[0..config_len], &diag) catch return null;
    };
    const parse: zmd.Options = if (options == 0) .all else optsFrom(options);
    const d = zmd.doc.build(a, src, .{ .config = config, .parse = parse }) catch return null;
    var opts: zmd.exporters.html.Options = .{};
    if (page) |po| if (po.chrome != 2) {
        opts.standalone = true;
        opts.page = .{
            .head = cstr(po.head),
            .styles = cstrs(a, po.styles, po.styles_len) catch return null,
            .scripts = cstrs(a, po.scripts, po.scripts_len) catch return null,
        };
    };
    const html_out = (zmd.exporters.html.render(a, &d, opts) catch return null).bytes;
    const out = host.allocSentinel(u8, html_out.len, 0) catch return null;
    @memcpy(out, html_out);
    if (out_len) |l| l.* = html_out.len;
    return out.ptr;
}

// ---- canvases (zmd.canvas; docs/canvas.md) ----

const cv = zmd.canvas;
const Canvas = cv.Model;

pub const ZMD_ECANVAS: c_int = -4;
pub const ZMD_ESTALE: c_int = -5;
pub const ZMD_EDUPID: c_int = -6;
pub const ZMD_ENOTFOUND: c_int = -7;

fn canvasCode(err: cv.model.Error) c_int {
    return switch (err) {
        error.OutOfMemory => ZMD_ENOMEM,
        error.InputTooLarge, error.PayloadTooLarge => ZMD_ETOOBIG,
        error.InvalidCanvas, error.UnsupportedCodec, error.UnsupportedVersion => ZMD_ECANVAS,
        error.CanvasStale => ZMD_ESTALE,
        error.DuplicateId => ZMD_EDUPID,
        error.NoSuchNode => ZMD_ENOTFOUND,
        error.InvalidGeometry => ZMD_EINVAL,
    };
}

/// ZmdStr: a UTF-8 string view; ptr NULL = absent.
pub const Str = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    fn of(s: ?[]const u8) Str {
        const x = s orelse return .{};
        return .{ .ptr = if (x.len == 0) "" else x.ptr, .len = x.len };
    }
    fn opt(s: Str) ?[]const u8 {
        const p = s.ptr orelse return null;
        return p[0..s.len];
    }
    fn req(s: Str) []const u8 {
        return s.opt() orelse "";
    }
};

pub const CanvasNode = extern struct {
    id: Str = .{},
    type: u32 = 0,
    background_style: i32 = -1,
    type_name: Str = .{},
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    color: Str = .{},
    file: Str = .{},
    subpath: Str = .{},
    url: Str = .{},
    label: Str = .{},
    background: Str = .{},
    text: Str = .{},
};

pub const CanvasEdge = extern struct {
    id: Str = .{},
    from_node: Str = .{},
    to_node: Str = .{},
    from_side: i8 = -1,
    to_side: i8 = -1,
    from_end: i8 = -1,
    to_end: i8 = -1,
    color: Str = .{},
    label: Str = .{},
};

fn optEnum(comptime E: type, v: anytype) ?E {
    if (v < 0) return null;
    return std.enums.fromInt(E, v);
}

fn intOf(e: anytype, comptime T: type) T {
    return if (e) |x| @intCast(@backingInt(x)) else -1;
}

fn nodeFrom(n: *const CanvasNode) ?cv.Node {
    const t = std.enums.fromInt(cv.NodeType, n.type) orelse return null;
    if (n.background_style >= 0 and optEnum(cv.BackgroundStyle, n.background_style) == null) return null;
    return .{
        .id = n.id.req(),
        .type = t,
        .type_name = if (t == .other) n.type_name.req() else @tagName(t),
        .x = n.x,
        .y = n.y,
        .width = n.width,
        .height = n.height,
        .color = n.color.opt(),
        .text = n.text.opt(),
        .file = n.file.opt(),
        .subpath = n.subpath.opt(),
        .url = n.url.opt(),
        .label = n.label.opt(),
        .background = n.background.opt(),
        .background_style = optEnum(cv.BackgroundStyle, n.background_style),
    };
}

fn edgeFrom(e: *const CanvasEdge) ?cv.Edge {
    inline for (.{ "from_side", "to_side" }) |f| if (@field(e, f) >= 0 and optEnum(cv.Side, @field(e, f)) == null) return null;
    inline for (.{ "from_end", "to_end" }) |f| if (@field(e, f) >= 0 and optEnum(cv.End, @field(e, f)) == null) return null;
    return .{
        .id = e.id.req(),
        .from_node = e.from_node.req(),
        .to_node = e.to_node.req(),
        .from_side = optEnum(cv.Side, e.from_side),
        .to_side = optEnum(cv.Side, e.to_side),
        .from_end = optEnum(cv.End, e.from_end),
        .to_end = optEnum(cv.End, e.to_end),
        .color = e.color.opt(),
        .label = e.label.opt(),
    };
}

fn setErr(err: ?*c_int, code_: c_int, msg: ?*?[*:0]u8, text: []const u8) void {
    if (err) |e| e.* = code_;
    if (msg) |m| {
        const s = host.allocSentinel(u8, text.len, 0) catch {
            m.* = null;
            return;
        };
        @memcpy(s, text);
        m.* = s.ptr;
    }
}

/// An empty canvas whose text nodes parse with `options`.
export fn zmd_canvas_new(options: u32) ?*Canvas {
    return Canvas.create(host, optsFrom(options)) catch null;
}

/// A Markdown file → a canvas (a file without `canvas:` opens as one text
/// node). `flags`: ZMD_CANVAS_NO_HASH_CHECK. On failure NULL, `*err` a
/// ZMD_E* code and `*msg` (if non-NULL) a message to zmd_free.
export fn zmd_canvas_load(utf8: ?[*]const u8, len: usize, options: u32, flags: u32, err: ?*c_int, msg: ?*?[*:0]u8) ?*Canvas {
    var diag: cv.Diagnostic = .{};
    const src: []const u8 = if (utf8) |p| p[0..len] else "";
    return Canvas.load(host, src, optsFrom(options), .{ .check_hash = flags & 1 == 0 }, &diag) catch |e| {
        setErr(err, canvasCode(e), msg, if (diag.msg.len > 0) diag.msg else @errorName(e));
        return null;
    };
}

/// A JSON Canvas (.canvas) file → a canvas.
export fn zmd_canvas_load_json_canvas(json: ?[*]const u8, len: usize, options: u32, err: ?*c_int, msg: ?*?[*:0]u8) ?*Canvas {
    var diag: cv.Diagnostic = .{};
    const src: []const u8 = if (json) |p| p[0..len] else "";
    return Canvas.loadJsonCanvas(host, src, optsFrom(options), &diag) catch |e| {
        setErr(err, canvasCode(e), msg, if (diag.msg.len > 0) diag.msg else @errorName(e));
        return null;
    };
}

export fn zmd_canvas_free(c: ?*Canvas) void {
    if (c) |m| m.destroy();
}

export fn zmd_canvas_set_options(c: ?*Canvas, options: u32) c_int {
    const m = c orelse return ZMD_EINVAL;
    m.setOptions(optsFrom(options)) catch |e| return canvasCode(e);
    return ZMD_OK;
}

/// The canvas as a Markdown file, over the loaded file's frontmatter.
/// `wrap` > 0 wraps the value in a YAML block. `*not_portable` (optional):
/// how many text nodes may still merge with a neighbor in other Markdown
/// readers. Free with zmd_free; NULL on no memory.
export fn zmd_canvas_save(c: ?*const Canvas, wrap: u32, out_len: ?*usize, not_portable: ?*usize) ?[*:0]u8 {
    const m = c orelse return null;
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    var diag: cv.Diagnostic = .{};
    const saved = m.save(arena.allocator(), .{ .wrap = wrap }, &diag) catch return null;
    if (not_portable) |n| n.* = saved.not_portable.len;
    return dupOut(saved.bytes, out_len);
}

/// The canvas as a JSON Canvas (.canvas) file. Free with zmd_free.
export fn zmd_canvas_to_json_canvas(c: ?*const Canvas, out_len: ?*usize) ?[*:0]u8 {
    const m = c orelse return null;
    var arena = std.heap.ArenaAllocator.init(host);
    defer arena.deinit();
    return dupOut(m.toJsonCanvas(arena.allocator()) catch return null, out_len);
}

fn dupOut(bytes: []const u8, out_len: ?*usize) ?[*:0]u8 {
    const out = host.allocSentinel(u8, bytes.len, 0) catch return null;
    @memcpy(out, bytes);
    if (out_len) |l| l.* = bytes.len;
    return out.ptr;
}

export fn zmd_canvas_node_count(c: ?*const Canvas) usize {
    return if (c) |m| m.nodeCount() else 0;
}

/// Node `i` (z-order, 0 = bottom). Strings are views valid until the next
/// mutating call on the canvas (or, for `text`, on the node's document).
export fn zmd_canvas_node(c: ?*const Canvas, i: usize, out: ?*CanvasNode) c_int {
    const m = c orelse return ZMD_EINVAL;
    const o = out orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    const n = m.node(i);
    o.* = .{
        .id = .of(n.id),
        .type = @backingInt(n.type),
        .background_style = intOf(n.background_style, i32),
        .type_name = .of(n.type_name),
        .x = n.x,
        .y = n.y,
        .width = n.width,
        .height = n.height,
        .color = .of(n.color),
        .file = .of(n.file),
        .subpath = .of(n.subpath),
        .url = .of(n.url),
        .label = .of(n.label),
        .background = .of(n.background),
        .text = if (m.doc(i)) |d| .of(d.src.items) else .{},
    };
    return ZMD_OK;
}

/// A text node's document, owned by the canvas (NULL for other types).
/// Read and edit it with the zmd_doc_* calls; don't free it.
export fn zmd_canvas_node_doc(c: ?*const Canvas, i: usize) ?*Doc {
    const m = c orelse return null;
    if (i >= m.nodeCount()) return null;
    return m.doc(i);
}

/// The index of the node with this id, or -1.
export fn zmd_canvas_find_node(c: ?*const Canvas, id: ?[*]const u8, len: usize) i64 {
    const m = c orelse return -1;
    const p = id orelse return -1;
    return if (m.findNode(p[0..len])) |i| @intCast(i) else -1;
}

/// Add a node on top; `text` seeds a text node's document. Strings are
/// copied. Returns its index, or a ZMD_E* code.
export fn zmd_canvas_add_node(c: ?*Canvas, spec: ?*const CanvasNode) i64 {
    const m = c orelse return ZMD_EINVAL;
    const n = nodeFrom(spec orelse return ZMD_EINVAL) orelse return ZMD_EINVAL;
    const i = m.addNode(n) catch |e| return canvasCode(e);
    return @intCast(i);
}

/// Replace node `i`'s fields (`text` only seeds a node turned into text).
/// A new id is renamed in edges.
export fn zmd_canvas_set_node(c: ?*Canvas, i: usize, spec: ?*const CanvasNode) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    const n = nodeFrom(spec orelse return ZMD_EINVAL) orelse return ZMD_EINVAL;
    m.setNode(i, n) catch |e| return canvasCode(e);
    return ZMD_OK;
}

export fn zmd_canvas_set_rect(c: ?*Canvas, i: usize, x: f64, y: f64, width: f64, height: f64) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    m.setRect(i, x, y, width, height) catch |e| return canvasCode(e);
    return ZMD_OK;
}

/// Node `i`'s extension key `key` (one JSON Canvas doesn't define, such as
/// `scale`): its value as compact JSON, or ptr NULL when absent. A view,
/// valid until the next mutating call on the canvas.
export fn zmd_canvas_node_extra(c: ?*const Canvas, i: usize, key: ?[*]const u8, key_len: usize) Str {
    const m = c orelse return .{};
    const k = key orelse return .{};
    if (i >= m.nodeCount()) return .{};
    for (m.node(i).extra) |f| if (std.mem.eql(u8, f.key, k[0..key_len])) return .of(f.json);
    return .{};
}

/// Set node `i`'s extension key `key` to the JSON value `json` (kept
/// verbatim), or remove it with `json` NULL. A key JSON Canvas defines, or
/// a value that isn't one JSON value: ZMD_ECANVAS.
export fn zmd_canvas_set_extra(c: ?*Canvas, i: usize, key: ?[*]const u8, key_len: usize, json: ?[*]const u8, json_len: usize) c_int {
    const m = c orelse return ZMD_EINVAL;
    const k = key orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    m.setExtra(i, k[0..key_len], if (json) |j| j[0..json_len] else null) catch |e| return canvasCode(e);
    return ZMD_OK;
}

/// Set node `i`'s color (a preset "1"–"6" or a hex color), or remove it
/// with `color` NULL or empty.
export fn zmd_canvas_set_color(c: ?*Canvas, i: usize, color: ?[*]const u8, color_len: usize) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    m.setColor(i, if (color) |p| p[0..color_len] else null) catch return ZMD_ENOMEM;
    return ZMD_OK;
}

/// Remove node `i` and its edges.
export fn zmd_canvas_remove_node(c: ?*Canvas, i: usize) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    m.removeNode(i);
    return ZMD_OK;
}

/// Move node `i` to z-position `to` (0 = bottom; clamped).
export fn zmd_canvas_move_node(c: ?*Canvas, i: usize, to: usize) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.nodeCount()) return ZMD_EINVAL;
    m.moveNode(i, to);
    return ZMD_OK;
}

export fn zmd_canvas_edge_count(c: ?*const Canvas) usize {
    return if (c) |m| m.edgeCount() else 0;
}

export fn zmd_canvas_edge(c: ?*const Canvas, i: usize, out: ?*CanvasEdge) c_int {
    const m = c orelse return ZMD_EINVAL;
    const o = out orelse return ZMD_EINVAL;
    if (i >= m.edgeCount()) return ZMD_EINVAL;
    const e = m.edge(i);
    o.* = .{
        .id = .of(e.id),
        .from_node = .of(e.from_node),
        .to_node = .of(e.to_node),
        .from_side = intOf(e.from_side, i8),
        .to_side = intOf(e.to_side, i8),
        .from_end = intOf(e.from_end, i8),
        .to_end = intOf(e.to_end, i8),
        .color = .of(e.color),
        .label = .of(e.label),
    };
    return ZMD_OK;
}

export fn zmd_canvas_find_edge(c: ?*const Canvas, id: ?[*]const u8, len: usize) i64 {
    const m = c orelse return -1;
    const p = id orelse return -1;
    return if (m.findEdge(p[0..len])) |i| @intCast(i) else -1;
}

export fn zmd_canvas_add_edge(c: ?*Canvas, spec: ?*const CanvasEdge) i64 {
    const m = c orelse return ZMD_EINVAL;
    const e = edgeFrom(spec orelse return ZMD_EINVAL) orelse return ZMD_EINVAL;
    const i = m.addEdge(e) catch |err| return canvasCode(err);
    return @intCast(i);
}

export fn zmd_canvas_set_edge(c: ?*Canvas, i: usize, spec: ?*const CanvasEdge) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.edgeCount()) return ZMD_EINVAL;
    const e = edgeFrom(spec orelse return ZMD_EINVAL) orelse return ZMD_EINVAL;
    m.setEdge(i, e) catch |err| return canvasCode(err);
    return ZMD_OK;
}

export fn zmd_canvas_remove_edge(c: ?*Canvas, i: usize) c_int {
    const m = c orelse return ZMD_EINVAL;
    if (i >= m.edgeCount()) return ZMD_EINVAL;
    m.removeEdge(i);
    return ZMD_OK;
}
