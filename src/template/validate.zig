//! Static validation — port of validateVariables / validateFilters from src/parser.ts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const js = @import("js.zig");

const Expr = ast.Expr;
const Node = ast.Node;
const ParserError = parser.ParserError;

const preset_variables = [_][]const u8{
    "author",  "content",       "contentHtml", "date",       "description", "domain",
    "favicon", "fullHtml",      "highlights",  "image",      "language",    "model",
    "modelId", "modelProvider", "published",   "transcript", "selection",   "selectionHtml",
    "site",    "title",         "time",        "url",        "words",
};

const special_prefixes = [_][]const u8{ "schema:", "selector:", "selectorHtml:", "meta:" };

/// Levenshtein distance over UTF-16 code units (like the reference).
pub fn levenshtein(arena: Allocator, a_wtf8: []const u8, b_wtf8: []const u8) Allocator.Error!usize {
    const a = try toUnits(arena, a_wtf8);
    const b = try toUnits(arena, b_wtf8);
    const row = try arena.alloc(usize, a.len + 1);
    for (row, 0..) |*c, j| c.* = j;
    for (b, 1..) |bc, i| {
        var prev_diag = row[0];
        row[0] = i;
        for (a, 1..) |ac, j| {
            const above = row[j];
            row[j] = if (bc == ac) prev_diag else @min(prev_diag + 1, @min(row[j - 1] + 1, above + 1));
            prev_diag = above;
        }
    }
    return row[a.len];
}

fn toUnits(arena: Allocator, s: []const u8) Allocator.Error![]u16 {
    var out: std.ArrayList(u16) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (d.cp >= 0x10000) {
            const v = d.cp - 0x10000;
            try out.append(arena, @intCast(0xD800 + (v >> 10)));
            try out.append(arena, @intCast(0xDC00 + (v & 0x3FF)));
        } else try out.append(arena, @intCast(d.cp));
        i += d.len;
    }
    return out.items;
}

/// Closest candidate by edit distance (ASCII case-insensitive), or null.
pub fn findSimilar(arena: Allocator, name: []const u8, candidates: []const []const u8) Allocator.Error!?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    const lname = try std.ascii.allocLowerString(arena, name);
    const nlen = js.utf16Len(name);
    for (candidates) |c| {
        const lc = try std.ascii.allocLowerString(arena, c);
        const d = try levenshtein(arena, lname, lc);
        const m: f64 = @floatFromInt(@max(nlen, js.utf16Len(c)));
        if (@as(f64, @floatFromInt(d)) < m / 2 and d < best_distance) {
            best_distance = d;
            best = c;
        }
    }
    return best;
}

const Scope = std.StringHashMapUnmanaged(void);

const Reference = struct { name: []const u8, line: u32, column: u32, scope: Scope };

fn cloneScope(arena: Allocator, s: *const Scope) Allocator.Error!Scope {
    return s.clone(arena);
}

fn isPreset(name: []const u8) bool {
    for (preset_variables) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

fn isValidVariable(name: []const u8, scope: *const Scope) bool {
    if (std.mem.startsWith(u8, name, "\"")) return true;
    for (special_prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    if (isPreset(name) or scope.contains(name)) return true;
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const first = name[0..dot];
    const br = std.mem.indexOfScalar(u8, first, '[') orelse first.len;
    const base = first[0..br];
    return isPreset(base) or scope.contains(base) or std.mem.eql(u8, base, "loop");
}

const NameInfo = struct { name: []const u8, line: u32, column: u32 };

fn variableName(e: *const Expr) ?NameInfo {
    return switch (e.data) {
        .identifier => |id| .{ .name = id.name, .line = e.line, .column = e.column },
        .filter => |f| variableName(f.value),
        .member => |m| variableName(m.object),
        .binary => |b| if (b.op == .nullish) variableName(b.left) else null,
        else => null,
    };
}

fn collectNodes(arena: Allocator, nodes: []const Node, defined: *Scope, refs: *std.ArrayList(Reference)) Allocator.Error!void {
    for (nodes) |*n| switch (n.data) {
        .text => {},
        .variable => |v| if (variableName(v.expression)) |info| {
            try refs.append(arena, .{ .name = info.name, .line = info.line, .column = info.column, .scope = try cloneScope(arena, defined) });
        },
        .set => |s| {
            try defined.put(arena, s.variable, {});
            try collectExpr(arena, s.value, defined, refs);
        },
        .@"if" => |i| {
            try collectExpr(arena, i.condition, defined, refs);
            try collectNodes(arena, i.consequent, defined, refs);
            for (i.elseifs) |e| {
                try collectExpr(arena, e.condition, defined, refs);
                try collectNodes(arena, e.body, defined, refs);
            }
            if (i.alternate) |alt| try collectNodes(arena, alt, defined, refs);
        },
        .@"for" => |f| {
            var loop_vars = try cloneScope(arena, defined);
            try loop_vars.put(arena, f.iterator, {});
            try loop_vars.put(arena, try std.fmt.allocPrint(arena, "{s}_index", .{f.iterator}), {});
            try collectExpr(arena, f.iterable, defined, refs);
            try collectNodes(arena, f.body, &loop_vars, refs);
        },
    };
}

fn collectExpr(arena: Allocator, e: *const Expr, defined: *Scope, refs: *std.ArrayList(Reference)) Allocator.Error!void {
    switch (e.data) {
        .identifier => |id| try refs.append(arena, .{ .name = id.name, .line = e.line, .column = e.column, .scope = try cloneScope(arena, defined) }),
        .filter => |f| {
            try collectExpr(arena, f.value, defined, refs);
            for (f.args) |a| try collectExpr(arena, a, defined, refs);
        },
        .binary => |b| {
            try collectExpr(arena, b.left, defined, refs);
            try collectExpr(arena, b.right, defined, refs);
        },
        .unary => |u| try collectExpr(arena, u.argument, defined, refs),
        .member => |m| {
            try collectExpr(arena, m.object, defined, refs);
            try collectExpr(arena, m.property, defined, refs);
        },
        .group => |g| try collectExpr(arena, g, defined, refs),
        .literal => {},
    }
}

pub fn validateVariables(arena: Allocator, nodes: []const Node) Allocator.Error![]ParserError {
    var warnings: std.ArrayList(ParserError) = .empty;
    var defined: Scope = .empty;
    var refs: std.ArrayList(Reference) = .empty;
    try collectNodes(arena, nodes, &defined, &refs);
    for (refs.items) |r| {
        if (isValidVariable(r.name, &r.scope)) continue;
        var msg: []const u8 = try std.fmt.allocPrint(arena, "Unknown variable \"{s}\"", .{r.name});
        if (try findSimilar(arena, r.name, &preset_variables)) |s| {
            msg = try std.fmt.allocPrint(arena, "{s}. Did you mean \"{s}\"?", .{ msg, s });
        }
        try warnings.append(arena, .{ .message = msg, .line = r.line, .column = r.column });
    }
    return warnings.items;
}

// ---------------------------------------------------------------------------
// Filter validation
// ---------------------------------------------------------------------------

const filter_mod = @import("filter.zig");
const jsops = @import("jsops.zig");

pub const FilterUsage = struct { name: []const u8, args: []*Expr, line: u32, column: u32 };

fn isLiteralArg(e: *const Expr) bool {
    return switch (e.data) {
        .literal => true,
        .group => |g| isLiteralArg(g),
        else => false,
    };
}

/// `/^["'].*["']$/` — `.` does not cross line terminators.
fn quotedSingleLine(s: []const u8) bool {
    if (s.len < 2 or (s[0] != '"' and s[0] != '\'')) return false;
    const last = s[s.len - 1];
    if (last != '"' and last != '\'') return false;
    var i: usize = 1;
    while (i < s.len - 1) {
        const d = js.decodeAt(s, i);
        switch (d.cp) {
            '\n', '\r', 0x2028, 0x2029 => return false,
            else => {},
        }
        i += d.len;
    }
    return true;
}

fn exprToParamString(arena: Allocator, e: *const Expr) Allocator.Error![]const u8 {
    switch (e.data) {
        .literal => |l| switch (l.value) {
            .string => |s| {
                if (quotedSingleLine(s) or std.mem.indexOf(u8, s, "\":\"") != null or std.mem.indexOf(u8, s, "':'") != null) return s;
                return @import("render.zig").formatArg(arena, .{ .string = s });
            },
            .number => |n| return js.numberToString(arena, n),
            .boolean => |b| return if (b) "true" else "false",
            .null => return "null",
        },
        .group => |g| return std.fmt.allocPrint(arena, "({s})", .{try exprToParamString(arena, g)}),
        .identifier => |id| return id.name,
        else => return "",
    }
}

fn collectFilterExpr(arena: Allocator, e: *const Expr, out: *std.ArrayList(FilterUsage)) Allocator.Error!void {
    switch (e.data) {
        .filter => |f| {
            try out.append(arena, .{ .name = f.name, .args = f.args, .line = e.line, .column = e.column });
            try collectFilterExpr(arena, f.value, out);
            for (f.args) |a| try collectFilterExpr(arena, a, out);
        },
        .binary => |b| {
            try collectFilterExpr(arena, b.left, out);
            try collectFilterExpr(arena, b.right, out);
        },
        .unary => |u| try collectFilterExpr(arena, u.argument, out),
        .member => |m| {
            try collectFilterExpr(arena, m.object, out);
            try collectFilterExpr(arena, m.property, out);
        },
        .group => |g| try collectFilterExpr(arena, g, out),
        .literal, .identifier => {},
    }
}

pub fn collectFilterNodes(arena: Allocator, nodes: []const Node, out: *std.ArrayList(FilterUsage)) Allocator.Error!void {
    for (nodes) |*n| switch (n.data) {
        .text => {},
        .variable => |v| try collectFilterExpr(arena, v.expression, out),
        .set => |s| try collectFilterExpr(arena, s.value, out),
        .@"if" => |i| {
            try collectFilterExpr(arena, i.condition, out);
            try collectFilterNodes(arena, i.consequent, out);
            for (i.elseifs) |e| {
                try collectFilterExpr(arena, e.condition, out);
                try collectFilterNodes(arena, e.body, out);
            }
            if (i.alternate) |alt| try collectFilterNodes(arena, alt, out);
        },
        .@"for" => |f| {
            try collectFilterExpr(arena, f.iterable, out);
            try collectFilterNodes(arena, f.body, out);
        },
    };
}

/// Unknown filters and invalid literal parameters, like the reference's `validateFilters`.
pub fn validateFilters(arena: Allocator, nodes: []const Node, registry: *const filter_mod.Registry) Allocator.Error![]ParserError {
    var errs: std.ArrayList(ParserError) = .empty;
    var usages: std.ArrayList(FilterUsage) = .empty;
    try collectFilterNodes(arena, nodes, &usages);
    const names = registry.keys();

    for (usages.items) |u| {
        const flt = registry.get(u.name) orelse {
            var msg: []const u8 = try std.fmt.allocPrint(arena, "Unknown filter \"{s}\"", .{u.name});
            if (try findSimilar(arena, u.name, names)) |s| msg = try std.fmt.allocPrint(arena, "{s}. Did you mean \"{s}\"?", .{ msg, s });
            try errs.append(arena, .{ .message = msg, .line = u.line, .column = u.column, .code = .UNKNOWN_FILTER });
            continue;
        };
        const vf = flt.validate orelse continue;
        var all_literal = true;
        for (u.args) |a| if (!isLiteralArg(a)) {
            all_literal = false;
            break;
        };
        if (!all_literal) continue;
        var param: ?[]const u8 = null;
        if (u.args.len > 0) {
            var buf: std.ArrayList(u8) = .empty;
            for (u.args, 0..) |a, i| {
                if (i > 0) try buf.append(arena, ',');
                try buf.appendSlice(arena, try exprToParamString(arena, a));
            }
            param = buf.items;
        }
        const r = try vf(arena, param);
        if (!r.valid and r.err != null) {
            try errs.append(arena, .{
                .message = try std.fmt.allocPrint(arena, "Filter \"{s}\" {s}", .{ u.name, r.err.? }),
                .line = u.line,
                .column = u.column,
                .code = .INVALID_FILTER_ARGUMENTS,
            });
        }
    }
    return errs.items;
}
