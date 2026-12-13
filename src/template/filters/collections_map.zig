//! The `map` filter (property paths and arrow-function style expressions).

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const js = @import("../js.zig");
const json = @import("../json.zig");
const jsops = @import("../jsops.zig");
const pu = @import("../parser_utils.zig");
const fu = @import("../filter_util.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter.Ctx;
const Err = errors.Err;
const Validation = filter.ParamValidation;

fn str(s: []const u8) Value {
    return .{ .string = s };
}

fn parseJson(arena: Allocator, s: []const u8) Allocator.Error!?Value {
    return json.parse(arena, s) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
}

const ArrowMatch = struct { name: []const u8, expr: []const u8 };

fn hasLineTerminator(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\n\r") != null or
        std.mem.indexOf(u8, s, "\u{2028}") != null or
        std.mem.indexOf(u8, s, "\u{2029}") != null;
}

fn skipSpace(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (!js.isJsSpace(d.cp)) break;
        i += d.len;
    }
    return i;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `/^\s*(\w+)\s*=>\s*(.+)$/`
fn matchArrow(s: []const u8) ?ArrowMatch {
    var i = skipSpace(s, 0);
    const ns = i;
    while (i < s.len and isWordByte(s[i])) i += 1;
    if (i == ns) return null;
    const name = s[ns..i];
    i = skipSpace(s, i);
    if (!std.mem.startsWith(u8, s[i..], "=>")) return null;
    i += 2;
    const rest = s[i..];
    var k = skipSpace(rest, 0);
    while (true) {
        const cand = rest[k..];
        if (cand.len > 0 and !hasLineTerminator(cand)) return .{ .name = name, .expr = cand };
        if (k == 0) return null;
        k -= 1;
        while (k > 0 and rest[k] & 0xC0 == 0x80) k -= 1;
    }
}

pub fn validateMap(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const msg = "requires a property path or arrow function (e.g., map:\"name\")";
    const p = param orelse return .{ .valid = false, .err = msg };
    if (p.len == 0) return .{ .valid = false, .err = msg };
    if (matchArrow(p) != null) return .{};
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    if (parts.len != 1 or pu.unquoteParamToken(parts[0]).len == 0) return .{ .valid = false, .err = msg };
    var it = std.mem.splitScalar(u8, pu.unquoteParamToken(parts[0]), '.');
    while (it.next()) |seg| {
        if (seg.len == 0) return .{ .valid = false, .err = "property path cannot contain empty segments" };
    }
    return .{};
}

/// `s.replace(/^["'](.+)["']$/, '$1')`
fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 3 and (s[0] == '"' or s[0] == '\'') and (s[s.len - 1] == '"' or s[s.len - 1] == '\'')) {
        const mid = s[1 .. s.len - 1];
        if (!hasLineTerminator(mid)) return mid;
    }
    return s;
}

fn isPropChar(c: u8) bool {
    return isWordByte(c) or c == '.' or c == '[' or c == ']';
}

/// `path.split(/[.\[\]]/).filter(Boolean).reduce((cur, key) => ownProperty(cur, key).value, obj)`
fn getNestedProperty(arena: Allocator, obj: Value, path: []const u8) Allocator.Error!Value {
    var current = obj;
    var it = std.mem.tokenizeAny(u8, path, ".[]");
    while (it.next()) |key| {
        const p = try jsops.ownPropertyStr(arena, current, key);
        current = if (p.exists) p.value else .undefined;
    }
    return current;
}

fn evaluateExpression(arena: Allocator, expression: []const u8, item: Value, arg_name: []const u8) Allocator.Error!Value {
    if (item == .string) return item;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < expression.len) {
        if (std.mem.startsWith(u8, expression[i..], arg_name)) {
            const after = i + arg_name.len;
            if (after < expression.len and expression[after] == '.') {
                var e = after + 1;
                while (e < expression.len and isPropChar(expression[e])) e += 1;
                if (e > after + 1) {
                    const v = try getNestedProperty(arena, item, expression[after + 1 .. e]);
                    try out.appendSlice(arena, (try json.stringify(arena, v, "")) orelse "undefined");
                    i = e;
                    continue;
                }
            }
        }
        try out.append(arena, expression[i]);
        i += 1;
    }
    if (try parseJson(arena, out.items)) |v| return v;
    return str(stripQuotes(out.items));
}

fn mapWithArrow(ctx: *Ctx, input: []const u8, param: []const u8) Err!Value {
    const arena = ctx.arena;
    const array: Value = (try parseJson(arena, input)) orelse .{ .array = try arena.dupe(Value, &.{str(input)}) };
    if (array != .array) return str(input);
    const m = matchArrow(param) orelse return str(input);
    const arg_name = m.name;
    const expression = m.expr;

    var expr = js.trim(expression);
    if (expr.len >= 2 and expr[0] == '(' and expr[expr.len - 1] == ')') expr = js.trim(expr[1 .. expr.len - 1]);

    const is_obj = expr.len >= 2 and expr[0] == '{' and expr[expr.len - 1] == '}';
    const is_dq = expr.len >= 1 and expr[0] == '"' and expr[expr.len - 1] == '"';
    const is_sq = expr.len >= 1 and expr[0] == '\'' and expr[expr.len - 1] == '\'';

    const items = array.array;
    const out = try arena.alloc(Value, items.len);
    for (items, 0..) |item, idx| {
        if (is_obj) {
            const mapped = try Object.create(arena);
            const assignments = try pu.splitParams(arena, expr[1 .. expr.len - 1]);
            for (assignments) |assignment| {
                const pair = pu.splitParamPair(assignment);
                const val = pair[1] orelse continue;
                const clean_key = stripQuotes(pair[0]);
                try mapped.set(arena, clean_key, try evaluateExpression(arena, val, item, arg_name));
            }
            out[idx] = .{ .object = mapped };
        } else if (is_dq or is_sq) {
            const literal: []const u8 = if (expr.len >= 2) expr[1 .. expr.len - 1] else "";
            const needle = try std.fmt.allocPrint(arena, "${{{s}}}", .{arg_name});
            const replacement = try jsops.toString(arena, item);
            out[idx] = str(try std.mem.replaceOwned(u8, arena, literal, needle, replacement));
        } else {
            out[idx] = try evaluateExpression(arena, expression, item, arg_name);
        }
    }
    return str(try fu.toJson(arena, .{ .array = out }));
}

fn propertyPath(ctx: *Ctx, param: []const u8) ?[]const u8 {
    if (ctx.raw_arguments) |ra| {
        if (ra.len > 0 and ra[0] != .undefined) return if (ra[0] == .string) ra[0].string else null;
    }
    return pu.unquoteParamToken(pu.unwrapParamList(param));
}

pub fn map(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const p = param orelse return str(value);
    if (matchArrow(p) != null) return mapWithArrow(ctx, value, p);

    const path = propertyPath(ctx, p) orelse "";
    if (path.len == 0) return fu.collectionInputValue(ctx, value, false);
    const input = try fu.collectionInputValue(ctx, value, false);
    if (input != .array) return input;
    const out = try ctx.arena.alloc(Value, input.array.len);
    for (input.array, 0..) |item, i| {
        const prop = try fu.ownPropertyAtPath(ctx.arena, item, path);
        out[i] = if (prop.exists) prop.value else .null;
    }
    return .{ .array = out };
}
