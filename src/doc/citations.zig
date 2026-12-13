//! Citations: `[@key, p. 4]` against the bibliography (`references:` in
//! the front matter or config), numeric or author-year.

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const yaml = @import("../yaml.zig");
const root = @import("root.zig");

const Doc = root.Doc;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;
const Value = yaml.Value;

/// One cited work in a citation: `[@key, p. 12]`.
pub const Cite = struct {
    key: []const u8,
    locator: []const u8 = "",
    /// The citation's text: "3" (numeric) or "Smith 2020" (author-year),
    /// locator included. Exporters add the brackets.
    text: []const u8,
};

/// A cited entry of the bibliography (`references:` in frontmatter or config).
pub const Ref = struct {
    key: []const u8,
    /// Position in the reference list, from 1.
    num: u32,
    /// "Smith, J., and A. Doe"; as written when given as plain strings.
    authors: []const u8 = "",
    /// For author-year citations: "Smith", "Smith and Doe", "Smith et al."
    short: []const u8 = "",
    year: []const u8 = "",
    title: []const u8 = "",
    container: []const u8 = "",
    publisher: []const u8 = "",
    url: []const u8 = "",
    note: []const u8 = "",
};

pub const CiteStyle = enum { numeric, author_year };

/// `[@key]` that isn't a section/figure/table id cites the bibliography
/// (`references:`). Numeric style numbers entries by first citation;
/// author-year (`citation-style: author-year`) sorts them by author.
pub fn run(d: *Doc) !void {
    const list = Value.items(d.meta.get("references"));
    const style = d.meta.getStr("citation-style") orelse d.meta.getStr("citation_style") orelse "numeric";
    d.cite_style = if (std.mem.eql(u8, style, "author-year") or std.mem.eql(u8, style, "author-date")) .author_year else .numeric;
    var known: std.StringHashMapUnmanaged(Value) = .empty;
    for (list) |r| if (r.getStr("id")) |key| try known.put(d.a, key, r);

    var order: std.StringHashMapUnmanaged(u32) = .empty; // key → index in refs
    for (d.nodes, 0..) |n, ii| {
        if (n.kind != .xref) continue;
        const i: u32 = @intCast(ii);
        const body = d.aux(i);
        // A plain `[@id]` that names something in the document stays a cross-reference.
        if (d.labels.contains(body)) continue;
        var cites: std.ArrayList(Cite) = .empty;
        var it = std.mem.splitScalar(u8, body, ';');
        while (it.next()) |raw| {
            var item = std.mem.trim(u8, raw, " \t");
            if (item.len > 0 and item[0] == '@') item = item[1..];
            const comma = std.mem.indexOfScalar(u8, item, ',') orelse item.len;
            const key = std.mem.trim(u8, item[0..comma], " ");
            const locator = if (comma < item.len) std.mem.trim(u8, item[comma + 1 ..], " ") else "";
            const entry = known.get(key) orelse {
                try d.warn("unresolved citation or cross-reference [@{s}]", .{key});
                continue;
            };
            if (!order.contains(key)) {
                try order.put(d.a, key, @intCast(d.refs.items.len));
                try d.refs.append(d.a, try refOf(d.a, key, entry));
            }
            try cites.append(d.a, .{ .key = key, .locator = locator, .text = "" });
        }
        if (cites.items.len > 0) try d.cites.put(d.a, i, cites.items);
    }

    if (d.cite_style == .author_year) {
        std.mem.sort(Ref, d.refs.items, {}, struct {
            fn lt(_: void, x: Ref, y: Ref) bool {
                const o = std.ascii.orderIgnoreCase(x.short, y.short);
                return if (o != .eq) o == .lt else std.mem.lessThan(u8, x.year, y.year);
            }
        }.lt);
    }
    var num_of: std.StringHashMapUnmanaged(u32) = .empty;
    for (d.refs.items, 0..) |*r, k| {
        r.num = @intCast(k + 1);
        try num_of.put(d.a, r.key, r.num);
        try d.labels.put(d.a, try std.fmt.allocPrint(d.a, "ref-{s}", .{r.key}), try std.fmt.allocPrint(d.a, "[{d}]", .{r.num}));
    }
    if (d.refs.items.len > 0) {
        try d.labels.put(d.a, "refs", "References");
        try d.toc.append(d.a, .{ .kind = .entry, .id = "refs", .num = "—", .text = "References" });
    }
    // Citation texts, now that numbers are final.
    var cit = d.cites.iterator();
    while (cit.next()) |kv| for (@constCast(kv.value_ptr.*)) |*c| {
        const r = d.refs.items[num_of.get(c.key).? - 1];
        const base = switch (d.cite_style) {
            .numeric => try std.fmt.allocPrint(d.a, "{d}", .{r.num}),
            .author_year => if (r.year.len > 0) try std.fmt.allocPrint(d.a, "{s} {s}", .{ r.short, r.year }) else r.short,
        };
        c.text = if (c.locator.len > 0) try std.fmt.allocPrint(d.a, "{s}, {s}", .{ base, c.locator }) else base;
    };
}

/// A bibliography entry from CSL-ish YAML:
///   id, title, author (string, list of strings, or list of {family, given}),
///   year | issued (2020, "2020-05-01", {year: 2020}), container-title |
///   journal, publisher, url | doi, note.
fn refOf(a: Allocator, key: []const u8, v: Value) !Ref {
    var r: Ref = .{ .key = key, .num = 0 };
    r.title = v.getStr("title") orelse "";
    r.container = v.getStr("container-title") orelse v.getStr("journal") orelse v.getStr("container") orelse v.getStr("court") orelse "";
    r.publisher = v.getStr("publisher") orelse "";
    r.note = v.getStr("note") orelse "";
    r.url = v.getStr("url") orelse if (v.getStr("doi")) |doi| try std.fmt.allocPrint(a, "https://doi.org/{s}", .{doi}) else "";
    const issued = v.getStr("year") orelse v.getStr("issued") orelse if (v.get("issued")) |iv| (iv.getStr("year") orelse "") else "";
    r.year = if (issued.len >= 4 and std.ascii.isDigit(issued[0])) issued[0..4] else issued;

    // authors: full list and the short form for author-year citations
    var full: std.ArrayList(u8) = .empty;
    var families: std.ArrayList([]const u8) = .empty;
    const author = v.get("author") orelse v.get("authors");
    var names: []const Value = &.{};
    var single: [1]Value = undefined;
    if (author) |au| switch (au) {
        .list => |l| names = l,
        .str, .map => {
            single[0] = au;
            names = &single;
        },
    };
    for (names, 0..) |nv, k| {
        var family: []const u8 = "";
        var shown: []const u8 = "";
        switch (nv) {
            .str => |sv| {
                shown = sv;
                family = if (std.mem.indexOfScalar(u8, sv, ',')) |c| std.mem.trim(u8, sv[0..c], " ") else if (std.mem.lastIndexOfScalar(u8, sv, ' ')) |sp| sv[sp + 1 ..] else sv;
            },
            .map => {
                family = nv.getStr("family") orelse nv.getStr("literal") orelse "";
                const given = nv.getStr("given") orelse "";
                shown = if (given.len > 0) try std.fmt.allocPrint(a, "{s}, {s}", .{ family, given }) else family;
            },
            .list => continue,
        }
        if (k > 0) try full.appendSlice(a, if (k == names.len - 1) (if (names.len > 2) ", and " else " and ") else ", ");
        try full.appendSlice(a, shown);
        try families.append(a, family);
    }
    r.authors = full.items;
    r.short = switch (families.items.len) {
        0 => if (r.title.len > 0) r.title else key,
        1 => families.items[0],
        2 => try std.fmt.allocPrint(a, "{s} and {s}", .{ families.items[0], families.items[1] }),
        else => try std.fmt.allocPrint(a, "{s} et al.", .{families.items[0]}),
    };
    return r;
}
