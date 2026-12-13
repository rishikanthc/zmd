//! Pass 1 of resolution: attach `{attrs}` lines and `: captions` to their
//! blocks, then number parts (I, II), sections (01), subsections (2.1),
//! appendices (A), figures and captioned tables (3, or A1 in an appendix),
//! assign ids (part1, s1, s2-1, appA, fig3, tab7, abstract) and build the
//! contents and the cross-reference labels.
//!
//! Front matter it reads: `numbering: {sections: "01", parts: I|none|unnumbered}`,
//! `toc_depth: 1..3`. Parts: `I` numbers them (Part I, II) and lists them in
//! the contents; `none` keeps them as unlabelled dividers, out of the
//! contents; `unnumbered` lists them in the contents by their text, with no
//! number (plain notes, where `#` headings are the top level).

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

pub fn run(d: *Doc) !void {
    const nodes = d.nodes;
    // Pass A: attach attribute lines and captions to their blocks.
    var prev = try d.a.alloc(u32, nodes.len);
    @memset(prev, none);
    for (nodes, 0..) |n, i| if (n.next != none) {
        prev[n.next] = @intCast(i);
    };
    for (nodes, 0..) |n, ii| {
        const i: u32 = @intCast(ii);
        switch (n.kind) {
            .attributes => if (n.next != none) {
                d.info[n.next].attrs_line = i;
            },
            .caption => {
                const p = prev[i];
                const pk: Kind = if (p == none) .document else nodes[p].kind;
                if (p != none and pk == .table) {
                    d.info[p].caption = i;
                    d.info[i].role = .table_caption;
                } else if (p != none and pk == .math_block) {
                    d.info[p].caption = i;
                    d.info[i].role = .eq_caption;
                } else if (p != none and d.isDiagram(p)) {
                    d.info[p].caption = i;
                    d.info[i].role = .figure_caption;
                } else if (p != none and pk == .paragraph and d.loneImage(p) != null and
                    !(n.parent != none and d.isDiv(n.parent, "figure")))
                {
                    // `![…](…)` alone in a paragraph, then `: caption`: an implicit figure.
                    d.info[p].caption = i;
                    d.info[i].role = .figure_caption;
                } else if (n.parent != none and d.isDiv(n.parent, "figure")) {
                    d.info[n.parent].caption = i;
                    d.info[i].role = .figure_caption;
                }
            },
            else => {},
        }
    }

    // Pass B: numbering and ids, in document order.
    const numbering = d.meta.get("numbering") orelse Value{ .map = &.{} };
    const pad: usize = if (numbering.getStr("sections")) |f| f.len else 2;
    var part: usize = 0;
    var sec: usize = 0;
    var sub: usize = 0;
    var subsub: usize = 0;
    var app: usize = 0;
    // Contents depth: 1 sections, 2 + subsections, 3 + sub-subsections.
    const toc_depth: usize = if (d.meta.getStr("toc_depth")) |t| std.fmt.parseInt(usize, t, 10) catch 3 else 3;
    var fig: usize = 0;
    var tab: usize = 0;
    for (nodes, 0..) |n, ii| {
        const i: u32 = @intCast(ii);
        const top = n.parent == 0;
        switch (n.kind) {
            .heading => {
                const level = n.flags & 7;
                const at = d.aux(i);
                const explicit = root.idOf(at);
                const text = try d.plainText(i);
                if (!top or attrs.Iterator.has(at, .flag, "-") or attrs.Iterator.has(at, .class, "unnumbered")) {
                    if (explicit.len > 0) d.info[i].id = explicit;
                    continue;
                }
                switch (level) {
                    1 => {
                        part += 1;
                        const id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "part{d}", .{part});
                        const short = attrs.Iterator.get(at, "toc") orelse text;
                        const parts = numbering.getStr("parts") orelse "I";
                        // `parts: none` / `unnumbered`: no "Part I"; a reference
                        // shows the heading. `none` keeps them out of the
                        // contents (dividers), `unnumbered` lists them by text.
                        if (std.mem.eql(u8, parts, "none") or std.mem.eql(u8, parts, "unnumbered")) {
                            d.info[i] = .{ .id = id };
                            try d.labels.put(d.a, id, text);
                            if (parts[0] == 'u') try d.toc.append(d.a, .{ .kind = .part, .node = i, .id = id, .text = short });
                            continue;
                        }
                        const roman = try toRoman(d.a, part);
                        d.info[i] = .{ .num = roman, .id = id };
                        try d.labels.put(d.a, id, try std.fmt.allocPrint(d.a, "Part {s}", .{roman}));
                        try d.toc.append(d.a, .{ .kind = .part, .node = i, .id = id, .num = roman, .text = try std.fmt.allocPrint(d.a, "Part {s} · {s}", .{ roman, short }) });
                    },
                    2 => {
                        if (app > 0 or attrs.Iterator.has(at, .class, "appendix")) {
                            app += 1;
                            fig = 0;
                            tab = 0;
                            const letter = try d.a.dupe(u8, &.{@as(u8, @intCast('A' + (app - 1) % 26))});
                            d.info[i] = .{ .num = letter, .id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "app{s}", .{letter}) };
                            try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Appendix {s}", .{letter}));
                        } else {
                            sec += 1;
                            sub = 0;
                            subsub = 0;
                            const num = try std.fmt.allocPrint(d.a, "{d:0>[1]}", .{ sec, pad });
                            d.info[i] = .{ .num = num, .id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "s{d}", .{sec}) };
                            try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Section {s}", .{num}));
                        }
                        try d.toc.append(d.a, .{ .kind = .entry, .node = i, .id = d.info[i].id, .num = d.info[i].num, .text = attrs.Iterator.get(at, "toc") orelse text });
                    },
                    3 => {
                        if (app > 0 or sec == 0) {
                            if (explicit.len > 0) d.info[i].id = explicit;
                            continue;
                        }
                        sub += 1;
                        subsub = 0;
                        const num = try std.fmt.allocPrint(d.a, "{d}.{d}", .{ sec, sub });
                        d.info[i] = .{ .num = num, .id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "s{d}-{d}", .{ sec, sub }) };
                        try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Section {s}", .{num}));
                        if (toc_depth >= 2) try d.toc.append(d.a, .{ .kind = .sub, .node = i, .id = d.info[i].id, .num = num, .text = attrs.Iterator.get(at, "toc") orelse text });
                    },
                    4 => {
                        if (app > 0 or sec == 0 or sub == 0) {
                            if (explicit.len > 0) d.info[i].id = explicit;
                            continue;
                        }
                        subsub += 1;
                        const num = try std.fmt.allocPrint(d.a, "{d}.{d}.{d}", .{ sec, sub, subsub });
                        d.info[i] = .{ .num = num, .id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "s{d}-{d}-{d}", .{ sec, sub, subsub }) };
                        try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Section {s}", .{num}));
                        if (toc_depth >= 3) try d.toc.append(d.a, .{ .kind = .sub2, .node = i, .id = d.info[i].id, .num = num, .text = attrs.Iterator.get(at, "toc") orelse text });
                    },
                    else => if (explicit.len > 0) {
                        d.info[i].id = explicit;
                    },
                }
            },
            .div => {
                const name = d.divName(i);
                const explicit = root.idOf(d.divAttrs(i));
                if (std.mem.eql(u8, name, "figure") and d.info[i].caption != none) {
                    fig += 1;
                    const num = try counter(d, app, fig);
                    d.info[i].num = num;
                    d.info[i].id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "fig{s}", .{num});
                    try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Figure {s}", .{num}));
                } else if (std.mem.eql(u8, name, "abstract") and top) {
                    d.info[i].id = if (explicit.len > 0) explicit else "abstract";
                    try d.toc.insert(d.a, 0, .{ .kind = .entry, .node = i, .id = d.info[i].id, .num = "—", .text = "Abstract" });
                    try d.labels.put(d.a, d.info[i].id, "Abstract");
                } else if (explicit.len > 0) d.info[i].id = explicit;
            },
            .paragraph => if (d.info[i].caption != none) {
                fig += 1;
                const num = try counter(d, app, fig);
                d.info[i].num = num;
                const explicit = root.idOf(d.figureAttrs(i));
                d.info[i].id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "fig{s}", .{num});
                try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Figure {s}", .{num}));
            },
            .table => if (d.info[i].caption != none) {
                tab += 1;
                const num = try counter(d, app, tab);
                d.info[i].num = num;
                const explicit = root.idOf(d.blockAttrs(i));
                d.info[i].id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "tab{s}", .{num});
                try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Table {s}", .{num}));
            },
            .code_block => if (d.isDiagram(i)) {
                d.has_diagrams = true;
                if (d.info[i].caption != none) {
                    fig += 1;
                    const num = try counter(d, app, fig);
                    d.info[i].num = num;
                    var explicit: []const u8 = "";
                    for (d.diagramAttrs(i)) |t| if (root.idOf(t).len > 0) {
                        explicit = root.idOf(t);
                    };
                    d.info[i].id = if (explicit.len > 0) explicit else try std.fmt.allocPrint(d.a, "fig{s}", .{num});
                    try d.labels.put(d.a, d.info[i].id, try std.fmt.allocPrint(d.a, "Figure {s}", .{num}));
                }
            },
            .math_span, .math_block => d.has_math = true,
            else => {},
        }
    }
}

/// "3", or "A1" inside appendix A.
fn counter(d: *Doc, app: usize, n: usize) ![]const u8 {
    if (app == 0) return std.fmt.allocPrint(d.a, "{d}", .{n});
    return std.fmt.allocPrint(d.a, "{c}{d}", .{ @as(u8, @intCast('A' + (app - 1) % 26)), n });
}
pub fn toRoman(a: Allocator, n_in: usize) ![]const u8 {
    const vals = [_]usize{ 1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1 };
    const syms = [_][]const u8{ "M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I" };
    var out: std.ArrayList(u8) = .empty;
    var n = n_in;
    for (vals, syms) |v, s| while (n >= v) : (n -= v) try out.appendSlice(a, s);
    return out.items;
}
