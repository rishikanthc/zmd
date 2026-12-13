//! Interactive widgets for the HTML export: what a `::: widget` holds, how
//! its code reaches the page, and the small runtime that mounts it.
//!
//! A widget's code comes from one of three places:
//!
//!   ::: widget {src=widgets/gauge.js}     a widget file
//!   ::: widget                            inline, in a ```` ```js ```` block inside
//!   ::: widget {name=poolW}               registered by name by a page script
//!
//! and alongside it, inside the widget: a ```` ```css ```` block (its style), a
//! ```` ```yaml ```` or ```` ```json ```` block (its data), and any other blocks: the
//! fallback, shown where there is no script (print, e-readers, JS off) and
//! replaced when the widget mounts. Attributes: `#id`, `.class`, `name=`,
//! `src=`, `height=` (reserved before it mounts, so the page doesn't jump),
//! `assets="a.json b.png"`.
//!
//! The page declares what is shared, in the frontmatter:
//!
//!   widgets: [widgets/board.js, widgets/board.css]   scripts (and styles) for every widget
//!   assets: [data/, img/logo.png]                    files widgets read (a directory: its files)
//!
//! and in ```` ```{=js} ```` / ```` ```{=css} ```` blocks anywhere in the page.
//!
//! Widget code is written as a module and runs as a plain script (no build
//! step, and a page opened from disk works: browsers won't load modules from
//! `file://`):
//!
//!   export default function (root, { data, ui, asset, json, text }) { … }
//!
//! A file or block without `export default` is the function's body, with
//! `root` and `ctx` in scope; a script that registers widgets itself
//! (`zmd.widget(name, mount)`) is included as it is. `export` before a helper
//! is dropped; `import` isn't supported (put shared code in `widgets:`).
//!
//! `asset(path)` is a file's URL as the page has it: a data URL in a single
//! file, a file beside the page when split. `json(path)` / `text(path)` fetch
//! it. Scripts written against the older `docma.widget` / `docma.widgets`
//! globals run as they are.

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const doc_mod = @import("../doc/root.zig");
const yaml = @import("../yaml.zig");
const core = @import("core.zig");

const Doc = doc_mod.Doc;
const Allocator = std.mem.Allocator;

/// Writes a file beside the page (split export); returns its URL from the page.
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    put: *const fn (ctx: ?*anyopaque, path: []const u8, data: []const u8) anyerror![]const u8,
};

/// A directory's files, as paths relative to the document (for `assets: data/`).
pub const Lister = struct {
    ctx: ?*anyopaque = null,
    list: *const fn (ctx: ?*anyopaque, dir: []const u8) anyerror![]const []const u8,
};

pub const Options = struct {
    /// Widgets run (false: only their fallback is written, as for an e-reader).
    enabled: bool = true,
    /// Reads widget files, page scripts and assets (paths relative to the document).
    files: ?core.FileReader = null,
    list: ?Lister = null,
    /// Where files go when split; null: everything inline, one file.
    out: ?Sink = null,
    /// More page scripts and styles than the frontmatter's (found by convention).
    scripts: []const []const u8 = &.{},
    /// HTML in a widget without fallback content, until it mounts (`{name}`: its name).
    placeholder: []const u8 = "",
};

/// A ```` ```lang ```` block inside a widget that is its code, style or data.
pub fn isPart(d: *const Doc, i: u32) bool {
    return partOf(d, i) != .fallback;
}

pub const Part = enum { js, css, data_yaml, data_json, fallback };

pub fn partOf(d: *const Doc, i: u32) Part {
    const n = d.nodes[i];
    if (n.kind != .code_block or n.parent == node.none or !d.isDiv(n.parent, "widget")) return .fallback;
    const info = std.mem.trim(u8, d.aux(i), " \t");
    const lang = info[0 .. std.mem.indexOfAny(u8, info, " \t{") orelse info.len];
    if (eqlAny(lang, &.{ "js", "javascript", "mjs" })) return .js;
    if (std.mem.eql(u8, lang, "css")) return .css;
    if (eqlAny(lang, &.{ "yaml", "yml" })) return .data_yaml;
    if (std.mem.eql(u8, lang, "json")) return .data_json;
    return .fallback;
}

/// The widget has blocks to show without its script.
pub fn hasFallback(d: *const Doc, i: u32) bool {
    var c = d.child(i);
    while (c) |x| : (c = d.next(x)) if (!isPart(d, x)) return true;
    return false;
}

fn eqlAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

/// The lines of a code block.
pub fn codeText(a: Allocator, d: *const Doc, i: u32) ![]const u8 {
    return d.codeTextAlloc(a, i);
}

/// A widget's data as JSON text: its ```` ```json ```` block as written, or its
/// ```` ```yaml ```` block converted. Null: no data.
pub fn dataJson(a: Allocator, d: *const Doc, i: u32) !?[]const u8 {
    var c = d.child(i);
    while (c) |x| : (c = d.next(x)) switch (partOf(d, x)) {
        .data_json => return std.mem.trim(u8, try codeText(a, d, x), " \n"),
        .data_yaml => {
            var diag: yaml.Diagnostic = .{};
            const v = yaml.parse(a, try codeText(a, d, x), &diag) catch return error.BadWidgetData;
            var out: std.ArrayList(u8) = .empty;
            try yaml.writeJson(a, &out, v);
            return out.items;
        },
        else => {},
    };
    return null;
}

/// Widget code as a classic script: `zmd.define(key, function () { … })`,
/// whose function returns the mount function. `export default X` becomes the
/// returned value; without it, the code is the mount function's body.
/// A script that registers widgets itself is returned unchanged.
pub fn module(a: Allocator, key: []const u8, code: []const u8, warnings: *std.ArrayList([]const u8)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var has_default = false;
    var body: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, code, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        const t = std.mem.trimStart(u8, line, " \t");
        const indent = line[0 .. line.len - t.len];
        if (std.mem.startsWith(u8, t, "export default ")) {
            has_default = true;
            try body.print(a, "{s}__default = {s}\n", .{ indent, t["export default ".len..] });
        } else if (std.mem.startsWith(u8, t, "export ") and !std.mem.startsWith(u8, t, "export {")) {
            try body.print(a, "{s}{s}\n", .{ indent, t["export ".len..] });
        } else if (std.mem.startsWith(u8, t, "import ") and (std.mem.indexOf(u8, t, " from ") != null or t.len > 7 and (t[7] == '"' or t[7] == '\''))) {
            try warnings.append(a, try std.fmt.allocPrint(a, "widget {s}, line {d}: `import` isn't supported (no bundler); put shared code in the page's `widgets:` scripts", .{ key, line_no }));
            try body.print(a, "{s}// (import left out) {s}\n", .{ indent, t });
        } else {
            try body.appendSlice(a, line);
            try body.append(a, '\n');
        }
    }
    const keyj = try jsonString(a, key);
    if (has_default) {
        try out.print(a, "zmd.define({s}, function () {{\nlet __default;\n{s}\nreturn __default;\n}});\n", .{ keyj, body.items });
    } else if (std.mem.indexOf(u8, code, "zmd.widget(") != null or std.mem.indexOf(u8, code, "docma.widget") != null) {
        try out.appendSlice(a, code); // it registers its widgets itself
    } else {
        try out.print(a, "zmd.define({s}, function () {{\nreturn function (root, ctx) {{\nconst {{ data, ui, asset, json, text }} = ctx;\n{s}\n}};\n}});\n", .{ keyj, body.items });
    }
    return out.items;
}

pub fn jsonString(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '<' => try out.appendSlice(a, "\\u003c"), // never `</script>` inside a script
        0...9, 11...31 => try out.print(a, "\\u{x:0>4}", .{c}),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
    return out.items;
}

/// `</script` inside inline code would end the element early: escaped.
pub fn scriptSafe(a: Allocator, js: []const u8) ![]const u8 {
    if (findCi(js, 0, "</script") == null) return js;
    var out: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (findCi(js, k, "</script")) |at| {
        try out.appendSlice(a, js[k..at]);
        try out.appendSlice(a, "<\\/");
        k = at + 2;
    }
    try out.appendSlice(a, js[k..]);
    return out.items;
}

fn findCi(s: []const u8, from: usize, needle: []const u8) ?usize {
    var k = from;
    while (k + needle.len <= s.len) : (k += 1) if (std.ascii.eqlIgnoreCase(s[k..][0..needle.len], needle)) return k;
    return null;
}

/// A media type for an asset, by extension.
pub fn mediaType(path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "application/octet-stream";
    const ext = path[dot + 1 ..];
    const table = [_][2][]const u8{
        .{ "json", "application/json" },        .{ "js", "text/javascript" },            .{ "css", "text/css" },
        .{ "csv", "text/csv" },                 .{ "tsv", "text/tab-separated-values" }, .{ "txt", "text/plain" },
        .{ "md", "text/markdown" },             .{ "svg", "image/svg+xml" },             .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },               .{ "jpeg", "image/jpeg" },               .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },              .{ "wasm", "application/wasm" },         .{ "woff2", "font/woff2" },
        .{ "geojson", "application/geo+json" }, .{ "html", "text/html" },
    };
    for (table) |t| if (std.ascii.eqlIgnoreCase(t[0], ext)) return t[1];
    return "application/octet-stream";
}

/// The runtime: `zmd.define`, `zmd.widget`, `zmd.start`, the `ui` helpers,
/// and docma's API over them.
pub const runtime = @embedFile("widgets.js");

// ================================================================== tests

test "widgets: modules, parts, data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var warns: std.ArrayList([]const u8) = .empty;

    const m1 = try module(a, "w1", "const k = 2;\nexport default function (root, ctx) {\n  root.textContent = k;\n}\nexport function helper() {}\n", &warns);
    try std.testing.expect(std.mem.indexOf(u8, m1, "zmd.define(\"w1\", function () {\nlet __default;\nconst k = 2;\n__default = function (root, ctx) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, m1, "\nfunction helper() {}") != null and std.mem.endsWith(u8, m1, "return __default;\n});\n"));

    const m2 = try module(a, "w2", "root.textContent = data.label;\n", &warns);
    try std.testing.expect(std.mem.indexOf(u8, m2, "return function (root, ctx) {\nconst { data, ui, asset, json, text } = ctx;\nroot.textContent = data.label;") != null);

    const m3 = try module(a, "b", "docma.widget(\"x\", function (root) {});\n", &warns);
    try std.testing.expectEqualStrings("docma.widget(\"x\", function (root) {});\n", m3);

    _ = try module(a, "w4", "import { x } from './lib.js';\nexport default () => {};\n", &warns);
    try std.testing.expectEqual(@as(usize, 1), warns.items.len);

    try std.testing.expectEqualStrings("a<\\/script>b", try scriptSafe(a, "a</script>b"));
    try std.testing.expectEqualStrings("\"x\\u003c/y\"", try jsonString(a, "x</y"));

    const d = try doc_mod.build(a,
        \\::: widget {#g}
        \\```js
        \\root.textContent = 1;
        \\```
        \\```yaml
        \\label: hi
        \\n: [1, 2]
        \\```
        \\Fallback text.
        \\:::
        \\
    , .{});
    const w = d.child(0).?;
    try std.testing.expect(hasFallback(&d, w));
    try std.testing.expectEqualStrings("{\"label\":\"hi\",\"n\":[1,2]}", (try dataJson(a, &d, w)).?);
}
