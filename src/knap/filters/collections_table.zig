//! The `table` and `table_pretty` filters (Markdown tables from JSON data).

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const json = @import("../json.zig");
const js = @import("../js.zig");
const jsops = @import("../jsops.zig");
const pu = @import("../parser_utils.zig");
const fu = @import("../filter_util.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const Ctx = filter.Ctx;
const Err = errors.Err;

fn str(s: []const u8) Value {
    return .{ .string = s };
}

const empty_cell: Value = .{ .string = "" };

/// Thrown inside formatTable where the reference throws a JS exception
/// (caught there and turned into a warning).
const Thrown = error{Thrown};

fn escapeCell(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    const s = try jsops.toString(arena, v);
    return std.mem.replaceOwned(u8, arena, s, "|", "\\|");
}

fn padTo(out: *std.ArrayList(u8), arena: Allocator, cell: []const u8, width: usize) Allocator.Error!void {
    try out.appendSlice(arena, cell);
    const w = fu.codePointLen(cell);
    if (width > w) try out.appendNTimes(arena, ' ', width - w);
}

fn renderTable(arena: Allocator, headers: []const Value, rows: []const []const Value, pretty: bool) Allocator.Error![]const u8 {
    const n = headers.len;
    const nh = try arena.alloc([]const u8, n);
    for (headers, 0..) |h, i| nh[i] = try escapeCell(arena, h);
    const nr = try arena.alloc([][]const u8, rows.len);
    for (rows, 0..) |row, r| {
        const cells = try arena.alloc([]const u8, n);
        for (0..n) |c| cells[c] = try escapeCell(arena, if (c < row.len) row[c] else empty_cell);
        nr[r] = cells;
    }

    var out: std.ArrayList(u8) = .empty;
    if (!pretty) {
        try out.appendSlice(arena, "| ");
        for (nh, 0..) |h, i| {
            if (i > 0) try out.appendSlice(arena, " | ");
            try out.appendSlice(arena, h);
        }
        try out.appendSlice(arena, " |\n| ");
        for (0..n) |i| {
            if (i > 0) try out.appendSlice(arena, " | ");
            try out.append(arena, '-');
        }
        try out.appendSlice(arena, " |");
        for (nr) |row| {
            try out.appendSlice(arena, "\n| ");
            for (row, 0..) |cell, i| {
                if (i > 0) try out.appendSlice(arena, " | ");
                try out.appendSlice(arena, cell);
            }
            try out.appendSlice(arena, " |");
        }
        return out.items;
    }

    const widths = try arena.alloc(usize, n);
    for (nh, 0..) |h, c| {
        var w = @max(3, fu.codePointLen(h));
        for (nr) |row| w = @max(w, fu.codePointLen(row[c]));
        widths[c] = w;
    }
    try formatRow(arena, &out, nh, widths);
    try out.appendSlice(arena, "\n| ");
    for (widths, 0..) |w, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try out.appendNTimes(arena, '-', w);
    }
    try out.appendSlice(arena, " |");
    for (nr) |row| {
        try out.append(arena, '\n');
        try formatRow(arena, &out, row, widths);
    }
    return out.items;
}

fn formatRow(arena: Allocator, out: *std.ArrayList(u8), row: []const []const u8, widths: []const usize) Allocator.Error!void {
    try out.appendSlice(arena, "| ");
    for (row, 0..) |cell, c| {
        if (c > 0) try out.appendSlice(arena, " | ");
        try padTo(out, arena, cell, widths[c]);
    }
    try out.appendSlice(arena, " |");
}

fn parseHeaders(arena: Allocator, params: ?[]const u8) Allocator.Error![]const Value {
    const p = params orelse return &.{};
    if (p.len == 0) return &.{};
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    const out = try arena.alloc(Value, parts.len);
    for (parts, 0..) |part, i| out[i] = str(pu.unquoteParamToken(part));
    return out;
}

fn pairValues(arena: Allocator, key: []const u8, v: Value) Allocator.Error![]const Value {
    return arena.dupe(Value, &.{ str(key), v });
}

/// Cells of an array-of-arrays row (strings spread by code point, like JS).
fn rowCells(arena: Allocator, row: Value) (Allocator.Error || Thrown)![]const Value {
    switch (row) {
        .array => |a| return a,
        .string => |s| {
            var out: std.ArrayList(Value) = .empty;
            var i: usize = 0;
            while (i < s.len) {
                const n: usize = js.decodeAt(s, i).len;
                try out.append(arena, str(s[i .. i + n]));
                i += n;
            }
            return out.items;
        },
        else => return error.Thrown,
    }
}

fn buildTable(arena: Allocator, data: Value, params: ?[]const u8, pretty: bool) (Allocator.Error || Thrown)!?[]const u8 {
    const custom = try parseHeaders(arena, params);

    if (data == .object) {
        const o = data.object;
        if (o.len() == 0) return null;
        const headers = try pairValues(arena, o.keys.items[0], o.vals.items[0]);
        const rows = try arena.alloc([]const Value, o.len() - 1);
        for (rows, 1..) |*r, i| r.* = try pairValues(arena, o.keys.items[i], o.vals.items[i]);
        return try renderTable(arena, headers, rows, pretty);
    }
    if (data != .array) return null;
    const items = data.array;

    if (items.len > 0 and items[0] == .array) {
        // widestRow: `row.length` (UTF-16 length for strings, NaN-poison otherwise)
        var max_cols: usize = 0;
        const rows = try arena.alloc([]const Value, items.len);
        for (items, 0..) |row, i| {
            switch (row) {
                .array => |a| max_cols = @max(max_cols, a.len),
                .string => |s| max_cols = @max(max_cols, js.utf16Len(s)),
                else => return error.Thrown,
            }
            rows[i] = try rowCells(arena, row);
        }
        const hn = if (custom.len > 0) @max(custom.len, max_cols) else max_cols;
        const headers = try arena.alloc(Value, hn);
        for (headers, 0..) |*h, i| h.* = if (i < custom.len) custom[i] else empty_cell;
        return try renderTable(arena, headers, rows, pretty);
    }

    if (items.len > 0 and items[0] == .object) {
        var headers: []const Value = custom;
        if (custom.len == 0) {
            const keys = items[0].object.keys.items;
            const hs = try arena.alloc(Value, keys.len);
            for (keys, 0..) |k, i| hs[i] = str(k);
            headers = hs;
        }
        const rows = try arena.alloc([]const Value, items.len);
        for (items, 0..) |row, r| {
            if (row.isNullish()) return error.Thrown;
            const cells = try arena.alloc(Value, headers.len);
            for (headers, 0..) |h, c| {
                const p = try jsops.ownPropertyStr(arena, row, h.string);
                cells[c] = if (p.exists and !p.value.isNullish()) p.value else empty_cell;
            }
            rows[r] = cells;
        }
        return try renderTable(arena, headers, rows, pretty);
    }

    if (custom.len > 0) {
        var rows: std.ArrayList([]const Value) = .empty;
        var i: usize = 0;
        while (i < items.len) : (i += custom.len) {
            try rows.append(arena, items[i..@min(items.len, i + custom.len)]);
        }
        return try renderTable(arena, custom, rows.items, pretty);
    }
    const rows = try arena.alloc([]const Value, items.len);
    for (items, 0..) |item, i| rows[i] = try arena.dupe(Value, &.{item});
    return try renderTable(arena, &.{str("Value")}, rows, pretty);
}

fn formatTable(ctx: *Ctx, value: []const u8, params: ?[]const u8, pretty: bool) Err!Value {
    const arena = ctx.arena;
    if (value.len == 0 or std.mem.eql(u8, value, "undefined") or std.mem.eql(u8, value, "null")) return str(value);

    const warn_msg = "Could not parse value as JSON table data";
    const data = json.parse(arena, value) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => {
            try ctx.warnCode(.INVALID_FILTER_INPUT, warn_msg);
            return str(value);
        },
    };
    const result = buildTable(arena, data, params, pretty) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Thrown => {
            try ctx.warnCode(.INVALID_FILTER_INPUT, warn_msg);
            return str(value);
        },
    };
    return str(result orelse value);
}

pub fn table(ctx: *Ctx, value: []const u8, params: ?[]const u8) Err!Value {
    return formatTable(ctx, value, params, false);
}

pub fn table_pretty(ctx: *Ctx, value: []const u8, params: ?[]const u8) Err!Value {
    return formatTable(ctx, value, params, true);
}
