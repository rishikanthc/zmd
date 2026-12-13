//! Footnotes: numbered by first reference.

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

/// A numbered footnote: label, number, and its definition node.
pub const Note = struct { label: []const u8, num: u32, def: u32 = none };

/// Number footnotes by first reference: refs and definitions get num
/// "1", "2" …, ids fnref-N (first reference) and fn-N (definition).
pub fn run(d: *Doc) !void {
    var by_label: std.StringHashMapUnmanaged(u32) = .empty; // label → index in notes
    for (d.nodes, 0..) |n, ii| {
        if (n.kind != .footnote_ref) continue;
        const i: u32 = @intCast(ii);
        const label = d.aux(i);
        const k = by_label.get(label) orelse blk: {
            const k: u32 = @intCast(d.notes.items.len);
            try d.notes.append(d.a, .{ .label = label, .num = k + 1 });
            try by_label.put(d.a, label, k);
            d.info[i].id = try std.fmt.allocPrint(d.a, "fnref-{d}", .{k + 1});
            break :blk k;
        };
        d.info[i].num = try std.fmt.allocPrint(d.a, "{d}", .{k + 1});
    }
    for (d.nodes, 0..) |n, ii| {
        if (n.kind != .footnote_def) continue;
        const i: u32 = @intCast(ii);
        const label = d.aux(i);
        if (by_label.get(label)) |k| {
            if (d.notes.items[k].def == none) {
                d.notes.items[k].def = i;
                d.info[i].num = try std.fmt.allocPrint(d.a, "{d}", .{k + 1});
                d.info[i].id = try std.fmt.allocPrint(d.a, "fn-{d}", .{k + 1});
            }
        } else try d.warn("footnote [^{s}] is never referenced", .{label});
    }
    for (d.notes.items) |note| if (note.def == none) try d.warn("footnote [^{s}] has no definition", .{note.label});
    if (d.notes.items.len > 0) {
        try d.labels.put(d.a, "notes", "Notes");
        // the entry points at the first definition in the source
        var first: u32 = none;
        for (d.notes.items) |note| if (note.def != none and (first == none or note.def < first)) {
            first = note.def;
        };
        try d.toc.append(d.a, .{ .kind = .entry, .id = "notes", .num = "—", .text = "Notes", .node = first });
    }
}
