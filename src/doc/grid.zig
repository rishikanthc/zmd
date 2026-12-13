//! A table as a rows × columns grid with the merge markers resolved: a
//! cell holding only `^` joins the cell above (rowspan), only `<` the cell
//! to its left (colspan). Merged cells are `hidden`.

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

pub const Cell = struct { node: u32, rowspan: u32 = 1, colspan: u32 = 1, hidden: bool = false };

/// A table's cells as a rows × columns grid, with the merge markers
/// resolved: a cell holding only `^` joins the cell above (rowspan), only
/// `<` the cell to its left (colspan). Merged cells are `hidden`.
pub const Grid = struct {
    rows: []const []Cell,
    /// Some cell spans rows.
    row_spans: bool,

    /// "grp-start" for a row that opens a rowspan group, "grp-cont" for a
    /// row covered by one, "" otherwise.
    pub fn rowGroup(g: Grid, d: *const Doc, ri: usize) []const u8 {
        if (!g.row_spans or ri == 0) return "";
        var starts = false;
        var covered = false;
        for (g.rows[ri]) |cell| {
            if (!cell.hidden and cell.rowspan > 1) starts = true;
            if (cell.hidden and cell.node != none and std.mem.eql(u8, std.mem.trim(u8, d.content(cell.node), " "), "^")) covered = true;
        }
        return if (starts) "grp-start" else if (covered) "grp-cont" else "";
    }
};

pub fn of(d: *const Doc, i: u32) !Grid {
    const ncols: usize = d.nodes[i].flags;
    var rows: std.ArrayList([]Cell) = .empty;
    var r = d.child(i);
    while (r) |row| : (r = d.next(row)) {
        const cells = try d.a.alloc(Cell, ncols);
        var c = d.child(row);
        var k: usize = 0;
        while (c) |cell| : ({
            c = d.next(cell);
            k += 1;
        }) if (k < ncols) {
            cells[k] = .{ .node = cell };
        };
        while (k < ncols) : (k += 1) cells[k] = .{ .node = none, .hidden = true };
        try rows.append(d.a, cells);
    }
    const g = rows.items;
    var spans = false;
    for (g, 0..) |cells, ri| for (cells, 0..) |*cell, ci| {
        if (cell.node == none) continue;
        const t = std.mem.trim(u8, d.content(cell.node), " ");
        if (ri > 1 and std.mem.eql(u8, t, "^")) {
            cell.hidden = true;
            var up = ri - 1;
            while (up > 0 and g[up][ci].hidden) up -= 1;
            g[up][ci].rowspan += 1;
            spans = true;
        } else if (ci > 0 and std.mem.eql(u8, t, "<")) {
            cell.hidden = true;
            var left = ci - 1;
            while (left > 0 and cells[left].hidden) left -= 1;
            cells[left].colspan += 1;
        }
    };
    return .{ .rows = g, .row_spans = spans };
}
