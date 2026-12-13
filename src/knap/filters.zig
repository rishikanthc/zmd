//! The standard filter registry (names and order follow src/filters/index.ts).

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("filter.zig");

pub const text = @import("filters/text.zig");
pub const collections = @import("filters/collections.zig");
pub const markup = @import("filters/markup.zig");
pub const numeric_html = @import("filters/numeric_html.zig");

const groups = .{ text, collections, markup, numeric_html };

/// Registration order of the reference (matters for "Did you mean" hints).
pub const order = [_][]const u8{
    "blockquote",  "bold",          "calc",      "callout",      "camel",      "capitalize",    "compact",
    "code",        "code_block",    "comment",   "date_modify",  "date",       "decode_uri",    "duration",
    "embed",       "encode_uri",    "escape_md", "first",        "footnote",   "fragment_link", "h1",
    "h2",          "h3",            "h4",        "h5",           "h6",         "hard_break",    "highlight",
    "hr",          "image",         "indent",    "italic",       "join",       "kebab",         "last",
    "length",      "link",          "list",      "lower",        "map",        "math",          "math_block",
    "merge",       "number_format", "nth",       "object",       "pascal",     "parse_json",    "reverse",
    "remove_attr", "remove_tags",   "replace",   "replace_tags", "round",      "safe_name",     "slice",
    "snake",       "sort",          "split",     "sum",          "strip_attr", "strip_md",      "strip_tags",
    "stripmd",     "strike",        "table",     "table_pretty", "template",   "title",         "trim",
    "truncate",    "truncatewords", "uncamel",   "unescape",     "unique",     "upper",         "wikilink",
    "yaml",        "yaml_property", "where",
};

fn find(name: []const u8) ?filter.Filter {
    inline for (groups) |g| {
        for (g.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.filter;
    }
    return null;
}

/// Fill `registry` with every implemented standard filter, in reference order.
pub fn populate(arena: Allocator, registry: *filter.Registry) Allocator.Error!void {
    for (order) |name| {
        if (find(name)) |f| try registry.put(arena, name, f);
    }
}

/// Names from `order` that have no implementation yet.
pub fn missing(arena: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (order) |name| if (find(name) == null) try out.append(arena, name);
    return out.items;
}

pub fn knownDivergence(template: []const u8, variables_json: []const u8, names: []const []const u8) ?[]const u8 {
    inline for (groups) |g| {
        if (g.knownDivergence(template, variables_json, names)) |r| return r;
    }
    return null;
}
