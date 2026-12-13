//! Filter group: collections (first, last, nth, slice, reverse, sort, unique,
//! compact, merge, join, length, map, where, sum, object, parse_json, yaml,
//! yaml_property, table, table_pretty).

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

const yaml_impl = @import("collections_yaml.zig");
const table_impl = @import("collections_table.zig");
const map_impl = @import("collections_map.zig");

pub const Entry = struct { name: []const u8, filter: filter.Filter };

pub const entries = [_]Entry{
    .{ .name = "first", .filter = .{ .func = first } },
    .{ .name = "last", .filter = .{ .func = last } },
    .{ .name = "nth", .filter = .{ .func = nth, .validate = validateNth, .example = "nth:2" } },
    .{ .name = "slice", .filter = .{ .func = slice, .validate = validateSlice, .example = "slice:0,5" } },
    .{ .name = "reverse", .filter = .{ .func = reverse } },
    .{ .name = "sort", .filter = .{ .func = sort, .validate = validateSort, .example = "sort:(\"name\", \"desc\")" } },
    .{ .name = "unique", .filter = .{ .func = unique } },
    .{ .name = "compact", .filter = .{ .func = compact } },
    .{ .name = "merge", .filter = .{ .func = merge } },
    .{ .name = "join", .filter = .{ .func = join, .example = "join:\", \"" } },
    .{ .name = "length", .filter = .{ .func = length } },
    .{ .name = "map", .filter = .{ .func = map_impl.map, .validate = map_impl.validateMap, .example = "map:x => x.name" } },
    .{ .name = "where", .filter = .{ .func = where, .validate = validateWhere, .example = "where:(\"published\", true)" } },
    .{ .name = "sum", .filter = .{ .func = sum, .validate = validateSum, .example = "sum:\"amount\"" } },
    .{ .name = "object", .filter = .{ .func = object, .validate = validateObject, .example = "object:\"keys\"" } },
    .{ .name = "parse_json", .filter = .{ .func = parse_json } },
    .{ .name = "yaml", .filter = .{ .func = yaml_impl.yaml, .validate = yaml_impl.validateYaml, .example = "yaml:flow" } },
    .{ .name = "yaml_property", .filter = .{ .func = yaml_impl.yaml_property, .validate = yaml_impl.validateYamlProperty, .example = "yaml_property:\"director\"" } },
    .{ .name = "table", .filter = .{ .func = table_impl.table } },
    .{ .name = "table_pretty", .filter = .{ .func = table_impl.table_pretty } },
};

/// Return a reason when a differential-test mismatch is a documented divergence
/// (see docs/template-divergences.md); null otherwise.
pub fn knownDivergence(template: []const u8, variables_json: []const u8, filters: []const []const u8) ?[]const u8 {
    // length/slice/reverse count Unicode code points, not UTF-16 units; they only
    // differ from the reference when the input has a non-BMP character. Another
    // filter in the chain can introduce one too (`highlight` emits a colour emoji).
    var uses = false;
    var emits_astral = false;
    for (filters) |f| {
        if (std.mem.eql(u8, f, "length") or std.mem.eql(u8, f, "slice") or std.mem.eql(u8, f, "reverse")) uses = true;
        if (std.mem.eql(u8, f, "highlight")) emits_astral = true;
    }
    if (uses and (emits_astral or hasAstral(variables_json) or hasAstral(template))) {
        return "length/slice/reverse operate on code points, not UTF-16 units (non-BMP characters in input)";
    }
    return null;
}

fn hasAstral(s: []const u8) bool {
    for (s) |c| if (c >= 0xF0) return true;
    return std.mem.indexOf(u8, s, "\\ud8") != null or std.mem.indexOf(u8, s, "\\uD8") != null;
}

test {
    _ = @import("collections_test.zig");
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

pub fn parseJson(arena: Allocator, s: []const u8) Allocator.Error!?Value {
    return json.parse(arena, s) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
}

pub fn str(s: []const u8) Value {
    return .{ .string = s };
}

pub fn jsonString(arena: Allocator, v: Value) Allocator.Error!Value {
    return str(try fu.toJson(arena, v));
}

fn isEmptyInput(s: []const u8) bool {
    return s.len == 0 or std.mem.eql(u8, s, "undefined") or std.mem.eql(u8, s, "null");
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

pub fn strictEq(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .undefined, .null => true,
        .bool => |x| x == b.bool,
        .number => |x| x == b.number,
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| x.ptr == b.array.ptr and x.len == b.array.len,
        .object => |x| x == b.object,
    };
}

// ---------------------------------------------------------------------------
// first / last
// ---------------------------------------------------------------------------

pub fn first(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const v = try fu.arrayInputValue(ctx, value);
    if (v != .array) return v;
    return if (v.array.len > 0) v.array[0] else .null;
}

pub fn last(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const v = try fu.arrayInputValue(ctx, value);
    if (v != .array) return v;
    return if (v.array.len > 0) v.array[v.array.len - 1] else .null;
}

// ---------------------------------------------------------------------------
// nth
// ---------------------------------------------------------------------------

pub fn validateNth(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    _ = arena;
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    if (std.mem.indexOfScalar(u8, p, ':') != null) {
        var it = std.mem.splitScalar(u8, p, ':');
        const positions = js.trim(it.next().?);
        const basis = js.trim(it.next().?);
        var pit = std.mem.splitScalar(u8, positions, ',');
        while (pit.next()) |n| {
            const v = jsops.parseInt10(js.trim(n));
            if (v == null or v.? < 1) return .{ .valid = false, .err = "positions must be positive numbers (e.g., nth:1,2,3:7)" };
        }
        const b = jsops.parseInt10(basis);
        if (b == null or b.? < 1) return .{ .valid = false, .err = "basis must be a positive number (e.g., nth:1,2,3:7)" };
        return .{};
    }
    const expr = js.trim(p);
    if (allDigits(expr)) return .{};
    if (expr.len > 1 and expr[expr.len - 1] == 'n' and allDigits(expr[0 .. expr.len - 1])) return .{};
    if (expr.len > 2 and std.mem.startsWith(u8, expr, "n+") and allDigits(expr[2..])) return .{};
    return .{ .valid = false, .err = "invalid syntax. Use number (2), multiplier (5n), offset (n+7), or basis (1,2:5)" };
}

pub fn nth(ctx: *Ctx, value: []const u8, params: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const data = try fu.arrayInputValue(ctx, value);
    if (data != .array) {
        if (data == .string and data.string.len > 0 and !std.mem.eql(u8, data.string, "undefined") and !std.mem.eql(u8, data.string, "null")) {
            if ((try parseJson(arena, value)) == null) {
                try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not parse value as a JSON array");
            }
        }
        return data;
    }
    const items = data.array;
    const p = params orelse return data;

    var out: std.ArrayList(Value) = .empty;
    if (std.mem.indexOfScalar(u8, p, ':') != null) {
        var it = std.mem.splitScalar(u8, p, ':');
        const positions = js.trim(it.next().?);
        const basis = jsops.parseInt10(js.trim(it.next().?));
        var wanted: std.ArrayList(f64) = .empty;
        var pit = std.mem.splitScalar(u8, positions, ',');
        while (pit.next()) |n| {
            if (jsops.parseInt10(js.trim(n))) |v| if (v > 0) try wanted.append(arena, v);
        }
        const b = basis orelse return .{ .array = &.{} };
        if (b == 0) return .{ .array = &.{} };
        for (items, 0..) |item, idx| {
            const pos = @rem(@as(f64, @floatFromInt(idx)), b) + 1;
            for (wanted.items) |w| if (w == pos) {
                try out.append(arena, item);
                break;
            };
        }
        return .{ .array = out.items };
    }

    const expr = js.trim(p);
    if (allDigits(expr)) {
        const position = jsops.parseInt10(expr).?;
        for (items, 0..) |item, idx| {
            if (@as(f64, @floatFromInt(idx + 1)) == position) try out.append(arena, item);
        }
        return .{ .array = out.items };
    }
    if (expr.len > 1 and expr[expr.len - 1] == 'n' and allDigits(expr[0 .. expr.len - 1])) {
        const m = jsops.parseInt10(expr[0 .. expr.len - 1]).?;
        if (m == 0) return .{ .array = &.{} };
        for (items, 0..) |item, idx| {
            if (@rem(@as(f64, @floatFromInt(idx + 1)), m) == 0) try out.append(arena, item);
        }
        return .{ .array = out.items };
    }
    if (expr.len > 2 and std.mem.startsWith(u8, expr, "n+") and allDigits(expr[2..])) {
        const offset = jsops.parseInt10(expr[2..]).?;
        for (items, 0..) |item, idx| {
            if (@as(f64, @floatFromInt(idx + 1)) >= offset) try out.append(arena, item);
        }
        return .{ .array = out.items };
    }
    return data;
}

// ---------------------------------------------------------------------------
// slice
// ---------------------------------------------------------------------------

fn paramParts(arena: Allocator, param: []const u8) Allocator.Error![][]const u8 {
    const parts = try pu.splitParams(arena, pu.unwrapParamList(param));
    for (parts) |*p| p.* = try pu.cleanParamToken(arena, p.*);
    return parts;
}

pub fn validateSlice(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{ .valid = false, .err = "requires at least a start index (e.g., slice:0,5)" };
    if (p.len == 0) return .{ .valid = false, .err = "requires at least a start index (e.g., slice:0,5)" };
    const parts = try paramParts(arena, p);
    if (parts.len > 2) return .{ .valid = false, .err = "accepts at most 2 parameters: start and end" };
    for (parts) |part| {
        if (part.len != 0 and jsops.parseInt10(part) == null) {
            return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "\"{s}\" is not a valid number", .{part}) };
        }
    }
    return .{};
}

fn optIndex(part: []const u8) ?f64 {
    if (part.len == 0) return null;
    return jsops.parseInt10(part);
}

/// Resolve JS `slice(start, end)` bounds against `len`.
fn sliceBounds(len: usize, start: ?f64, end: ?f64) struct { usize, usize } {
    const l: f64 = @floatFromInt(len);
    const s = start orelse 0;
    const e = end orelse l;
    const a = if (s < 0) @max(l + s, 0) else @min(s, l);
    const b = if (e < 0) @max(l + e, 0) else @min(e, l);
    const ai: usize = @intFromFloat(a);
    const bi: usize = @intFromFloat(b);
    return .{ ai, @max(ai, bi) };
}

pub fn slice(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const p = param orelse return str(value);
    if (value.len == 0) return str(value);
    const parts = try paramParts(arena, p);
    const start: ?f64 = if (parts.len > 0) optIndex(parts[0]) else null;
    const end: ?f64 = if (parts.len > 1) optIndex(parts[1]) else null;

    const parsed = try parseJson(arena, value);
    if (parsed == null and (value[0] == '[' or value[0] == '{')) {
        try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not parse structured value as JSON");
    }
    if (parsed != null and parsed.? == .array) {
        const arr = parsed.?.array;
        const b = sliceBounds(arr.len, start, end);
        const sliced = arr[b[0]..b[1]];
        if (sliced.len == 1) {
            if (sliced[0].isNullish()) return str("");
            return str(try jsops.toString(arena, sliced[0]));
        }
        return jsonString(arena, .{ .array = sliced });
    }
    // String slice, counted in code points.
    const cp_len = fu.codePointLen(value);
    const b = sliceBounds(cp_len, start, end);
    return str(fu.substrCodePoints(value, b[0], b[1]));
}

// ---------------------------------------------------------------------------
// reverse
// ---------------------------------------------------------------------------

fn reverseCodePoints(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, s.len);
    var end: usize = s.len;
    var i: usize = 0;
    while (i < s.len) {
        const n: usize = js.decodeAt(s, i).len;
        end -= n;
        @memcpy(out[end .. end + n], s[i .. i + n]);
        i += n;
    }
    return out;
}

pub fn reverse(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (isEmptyInput(value)) return str("");
    const parsed = (try parseJson(arena, value)) orelse return str(try reverseCodePoints(arena, value));
    switch (parsed) {
        .array => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |item, i| out[items.len - 1 - i] = item;
            return jsonString(arena, .{ .array = out });
        },
        .object => |o| {
            const n = try Object.create(arena);
            var i = o.len();
            while (i > 0) {
                i -= 1;
                try n.set(arena, o.keys.items[i], o.vals.items[i]);
            }
            return jsonString(arena, .{ .object = n });
        },
        else => return str(value),
    }
}

// ---------------------------------------------------------------------------
// sort
// ---------------------------------------------------------------------------

const SortParams = struct { property: ?[]const u8, direction: []const u8 };

fn parseSortParams(arena: Allocator, param: ?[]const u8) Allocator.Error!SortParams {
    const p = param orelse return .{ .property = null, .direction = "asc" };
    if (p.len == 0) return .{ .property = null, .direction = "asc" };
    const parts = try paramParts(arena, p);
    if (parts.len == 1 and (std.mem.eql(u8, parts[0], "asc") or std.mem.eql(u8, parts[0], "desc"))) {
        return .{ .property = null, .direction = parts[0] };
    }
    return .{
        .property = if (parts[0].len > 0) parts[0] else null,
        .direction = if (parts.len > 1 and parts[1].len > 0) parts[1] else "asc",
    };
}

pub fn validateSort(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    const parts = try paramParts(arena, p);
    if (parts.len > 2) return .{ .valid = false, .err = "accepts at most a property and direction" };
    if (parts.len == 2 and parts[0].len == 0) return .{ .valid = false, .err = "property cannot be empty" };
    const direction: []const u8 = if (parts.len == 1 and (std.mem.eql(u8, parts[0], "asc") or std.mem.eql(u8, parts[0], "desc")))
        parts[0]
    else if (parts.len > 1 and parts[1].len > 0) parts[1] else "asc";
    if (!std.mem.eql(u8, direction, "asc") and !std.mem.eql(u8, direction, "desc")) {
        return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid direction \"{s}\". Use \"asc\" or \"desc\"", .{direction}) };
    }
    return .{};
}

fn sortPropertyValue(arena: Allocator, v: Value, property: ?[]const u8) Allocator.Error!Value {
    const prop = property orelse return v;
    var current = v;
    var it = std.mem.splitScalar(u8, prop, '.');
    while (it.next()) |key| {
        if (current == .array or current == .object) {
            const p = try jsops.ownPropertyStr(arena, current, key);
            current = if (p.exists) p.value else .undefined;
        } else current = .undefined;
    }
    return current;
}

const SortItem = struct { item: Value, key: Value, text: []const u8 };

fn compareValues(l: SortItem, r: SortItem) f64 {
    if (strictEq(l.key, r.key)) return 0;
    if (l.key.isNullish()) return 1;
    if (r.key.isNullish()) return -1;
    if (l.key == .number and r.key == .number) return l.key.number - r.key.number;
    return switch (jsops.compareStrings(l.text, r.text)) {
        .lt => -1,
        .gt => 1,
        .eq => 0,
    };
}

const SortCtx = struct { desc: bool };

fn sortLess(c: SortCtx, l: SortItem, r: SortItem) bool {
    const cmp = compareValues(l, r);
    if (l.key.isNullish() or r.key.isNullish()) return cmp < 0;
    return (if (c.desc) -cmp else cmp) < 0;
}

pub fn sort(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const input = try fu.inputValue(ctx, value, false);
    if (input != .array) return input;
    const sp = try parseSortParams(arena, param);
    const items = try arena.alloc(SortItem, input.array.len);
    for (input.array, 0..) |item, i| {
        const key = try sortPropertyValue(arena, item, sp.property);
        const text: []const u8 = switch (key) {
            .string => |s| s,
            .undefined, .null => "",
            else => try fu.toJson(arena, key),
        };
        items[i] = .{ .item = item, .key = key, .text = text };
    }
    std.mem.sort(SortItem, items, SortCtx{ .desc = std.mem.eql(u8, sp.direction, "desc") }, sortLess);
    const out = try arena.alloc(Value, items.len);
    for (items, 0..) |it, i| out[i] = it.item;
    return .{ .array = out };
}

// ---------------------------------------------------------------------------
// unique
// ---------------------------------------------------------------------------

pub fn unique(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const parsed = (try parseJson(arena, value)) orelse return str(value);
    switch (parsed) {
        .array => |items| {
            var all_prim = true;
            for (items) |it| if (it == .array or it == .object or it == .null) {
                all_prim = false;
                break;
            };
            var out: std.ArrayList(Value) = .empty;
            if (all_prim) {
                for (items) |it| {
                    var dup = false;
                    for (out.items) |o| if (strictEq(o, it)) {
                        dup = true;
                        break;
                    };
                    if (!dup) try out.append(arena, it);
                }
            } else {
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                for (items) |it| {
                    const s = try fu.toJson(arena, it);
                    if ((try seen.getOrPut(arena, s)).found_existing) continue;
                    try out.append(arena, it);
                }
            }
            return jsonString(arena, .{ .array = out.items });
        },
        .object => |o| {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var keep: std.ArrayList(usize) = .empty;
            var i = o.len();
            while (i > 0) {
                i -= 1;
                const s = try fu.toJson(arena, o.vals.items[i]);
                if ((try seen.getOrPut(arena, s)).found_existing) continue;
                try keep.append(arena, i);
            }
            const n = try Object.create(arena);
            var j = keep.items.len;
            while (j > 0) {
                j -= 1;
                try n.set(arena, o.keys.items[keep.items[j]], o.vals.items[keep.items[j]]);
            }
            return jsonString(arena, .{ .object = n });
        },
        else => return str(value),
    }
}

// ---------------------------------------------------------------------------
// compact
// ---------------------------------------------------------------------------

fn isEmptyValue(v: Value) bool {
    return switch (v) {
        .undefined, .null => true,
        .string => |s| js.trim(s).len == 0,
        else => false,
    };
}

pub fn compact(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const input = try fu.inputValue(ctx, value, false);
    switch (input) {
        .array => |items| {
            var out: std.ArrayList(Value) = .empty;
            for (items) |it| if (!isEmptyValue(it)) try out.append(arena, it);
            return .{ .array = out.items };
        },
        .object => |o| {
            const n = try Object.create(arena);
            for (o.keys.items, o.vals.items) |k, v| if (!isEmptyValue(v)) try n.set(arena, k, v);
            return .{ .object = n };
        },
        else => return input,
    }
}

// ---------------------------------------------------------------------------
// merge
// ---------------------------------------------------------------------------

pub fn merge(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (isEmptyInput(value)) return str("[]");

    var values: []const Value = undefined;
    if (ctx.raw_value != null and ctx.raw_value.? == .array) {
        values = ctx.raw_value.?.array;
    } else if (try parseJson(arena, value)) |p| {
        values = if (p == .array) p.array else try arena.dupe(Value, &.{str(value)});
    } else {
        values = try arena.dupe(Value, &.{str(value)});
    }

    const p = param orelse return jsonString(arena, .{ .array = values });

    var list: []const u8 = p;
    if (ctx.raw_arguments) |ra| {
        if (ra.len == 1 and ra[0] == .string and std.mem.indexOfScalar(u8, ra[0].string, ',') != null) list = ra[0].string;
    }
    const tokens = try pu.splitParamList(arena, list);
    var out: std.ArrayList(Value) = .empty;
    try out.appendSlice(arena, values);
    for (tokens) |t| try out.append(arena, str(pu.unquoteParamToken(t)));
    return jsonString(arena, .{ .array = out.items });
}

// ---------------------------------------------------------------------------
// join
// ---------------------------------------------------------------------------

pub fn join(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (isEmptyInput(value)) return str("");
    const parsed = (try parseJson(arena, value)) orelse return str(value);
    if (parsed != .array) return str(value);

    var sep: []const u8 = ",";
    if (param) |p| {
        const s = pu.unquoteScalarParam(p) orelse sep;
        sep = try std.mem.replaceOwned(u8, arena, s, "\\n", "\n");
    }
    var out: std.ArrayList(u8) = .empty;
    for (parsed.array, 0..) |it, i| {
        if (i > 0) try out.appendSlice(arena, sep);
        if (it.isNullish()) continue;
        try out.appendSlice(arena, try jsops.toString(arena, it));
    }
    return str(out.items);
}

// ---------------------------------------------------------------------------
// length
// ---------------------------------------------------------------------------

pub fn length(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const v = try fu.inputValue(ctx, value, true);
    return switch (v) {
        .array => |a| fu.int(a.len),
        .object => |o| fu.int(o.len()),
        else => fu.int(fu.codePointLen(value)),
    };
}

// ---------------------------------------------------------------------------
// where / sum
// ---------------------------------------------------------------------------

fn pathProblem(path: []const u8) ?[]const u8 {
    if (path.len == 0) return "property path cannot be empty";
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |seg| if (seg.len == 0) return "property path cannot contain empty segments";
    return null;
}

pub fn validateWhere(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{ .valid = false, .err = "requires a property path and value" };
    if (p.len == 0) return .{ .valid = false, .err = "requires a property path and value" };
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    if (parts.len != 2) return .{ .valid = false, .err = "requires exactly a property path and value" };
    if (pathProblem(pu.unquoteParamToken(parts[0]))) |e| return .{ .valid = false, .err = e };
    return .{};
}

fn typedArgs(ctx: *Ctx, param: ?[]const u8) Allocator.Error![]const Value {
    if (ctx.raw_arguments) |ra| return ra;
    return (try pu.parseTypedParams(ctx.arena, param)) orelse &.{};
}

fn isScalar(v: Value) bool {
    return v == .null or v == .string or v == .number or v == .bool;
}

pub fn where(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const input = try fu.collectionInputValue(ctx, value, false);
    if (input != .array) return input;
    const args = try typedArgs(ctx, param);
    if (args.len < 2) return input;
    const path_v = args[0];
    const expected = args[1];
    if (path_v != .string or path_v.string.len == 0 or !isScalar(expected)) return input;
    var out: std.ArrayList(Value) = .empty;
    for (input.array) |item| {
        const p = try fu.ownPropertyAtPath(arena, item, path_v.string);
        if (p.exists and strictEq(p.value, expected)) try out.append(arena, item);
    }
    return .{ .array = out.items };
}

pub fn validateSum(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    if (parts.len != 1) return .{ .valid = false, .err = "accepts at most one property path" };
    if (pathProblem(pu.unquoteParamToken(parts[0]))) |e| return .{ .valid = false, .err = e };
    return .{};
}

pub fn sum(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const input = try fu.collectionInputValue(ctx, value, false);
    if (input != .array) return input;
    const args = try typedArgs(ctx, param);
    var path: ?[]const u8 = null;
    if (args.len > 0 and args[0] != .undefined) {
        if (args[0] != .string or args[0].string.len == 0) return input;
        path = args[0].string;
    }
    var total: f64 = 0;
    for (input.array) |item| {
        var candidate = item;
        if (path) |pth| {
            const p = try fu.ownPropertyAtPath(arena, item, pth);
            if (!p.exists) continue;
            candidate = p.value;
        }
        if (fu.finiteNumber(candidate)) |n| total += n;
    }
    return fu.num(total);
}

// ---------------------------------------------------------------------------
// object / parse_json
// ---------------------------------------------------------------------------

pub fn validateObject(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{ .valid = false, .err = "requires a parameter: \"array\", \"keys\", or \"values\"" };
    if (p.len == 0) return .{ .valid = false, .err = "requires a parameter: \"array\", \"keys\", or \"values\"" };
    const option = try pu.cleanScalarParam(arena, p);
    const o = option orelse "";
    if (!(std.mem.eql(u8, o, "array") or std.mem.eql(u8, o, "keys") or std.mem.eql(u8, o, "values"))) {
        return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid parameter \"{s}\". Use \"array\", \"keys\", or \"values\"", .{o}) };
    }
    return .{};
}

pub fn object(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const option = try pu.cleanScalarParam(arena, param);
    const parsed = (try parseJson(arena, value)) orelse {
        try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not parse value as JSON");
        return str(value);
    };
    const opt = option orelse return str(value);
    const is_array = std.mem.eql(u8, opt, "array");
    const is_keys = std.mem.eql(u8, opt, "keys");
    const is_values = std.mem.eql(u8, opt, "values");
    if (!(is_array or is_keys or is_values)) return str(value);

    var out: std.ArrayList(Value) = .empty;
    switch (parsed) {
        .array => |items| for (items, 0..) |it, i| {
            const k = try std.fmt.allocPrint(arena, "{d}", .{i});
            if (is_keys) {
                try out.append(arena, str(k));
            } else if (is_values) {
                try out.append(arena, it);
            } else try out.append(arena, try fu.array(arena, &.{ str(k), it }));
        },
        .object => |o| for (o.keys.items, o.vals.items) |k, v| {
            if (is_keys) {
                try out.append(arena, str(k));
            } else if (is_values) {
                try out.append(arena, v);
            } else try out.append(arena, try fu.array(arena, &.{ str(k), v }));
        },
        else => return str(value),
    }
    return jsonString(arena, .{ .array = out.items });
}

pub fn parse_json(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    if (ctx.raw_value) |rv| if (rv != .string) return rv;
    if (try parseJson(ctx.arena, value)) |v| return v;
    try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not parse value as JSON");
    return str(value);
}
