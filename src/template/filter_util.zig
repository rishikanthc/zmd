//! Helpers shared by the filters — port of filters/value_utils.ts and
//! filters/property_utils.ts, plus small Value constructors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const json = @import("json.zig");
const jsops = @import("jsops.zig");
const filter_mod = @import("filter.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter_mod.Ctx;

pub fn str(s: []const u8) Value {
    return .{ .string = s };
}

pub fn num(n: f64) Value {
    return .{ .number = n };
}

pub fn int(n: anytype) Value {
    return .{ .number = @floatFromInt(n) };
}

/// Build an array value from a list.
pub fn array(arena: Allocator, items: []const Value) Allocator.Error!Value {
    return .{ .array = try arena.dupe(Value, items) };
}

pub fn strArray(arena: Allocator, items: []const []const u8) Allocator.Error!Value {
    const out = try arena.alloc(Value, items.len);
    for (items, 0..) |s, i| out[i] = .{ .string = s };
    return .{ .array = out };
}

/// `JSON.stringify(v)`, or "" when it would be `undefined`.
pub fn toJson(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    return (try json.stringify(arena, v, "")) orelse "";
}

/// `finiteNumber`: finite numbers, or numeric strings that parse to one.
pub fn finiteNumber(v: Value) ?f64 {
    switch (v) {
        .number => |n| return if (std.math.isFinite(n)) n else null,
        .string => |s| {
            const t = js.trim(s);
            if (t.len == 0) return null;
            const n = js.stringToNumber(t);
            return if (std.math.isFinite(n)) n else null;
        },
        else => return null,
    }
}

/// Plain objects only (arrays, null and primitives are not).
pub fn isPlainObject(v: Value) bool {
    return v == .object;
}

fn startsWithBracket(s: []const u8) bool {
    return s.len > 0 and (s[0] == '[' or s[0] == '{');
}

fn parseCollection(arena: Allocator, value: []const u8, allow_leading_ws: bool, objects_too: bool) Allocator.Error!?Value {
    const text = if (allow_leading_ws) js.trimStart(value) else value;
    const ok = if (objects_too) startsWithBracket(text) else (text.len > 0 and text[0] == '[');
    if (!ok) return null;
    const parsed = json.parse(arena, value) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
    if (parsed == .array or (objects_too and parsed == .object)) return parsed;
    return null;
}

/// The raw value when it is an array/object, else a serialised collection parsed
/// from the string input, else the string itself.
pub fn inputValue(ctx: *Ctx, value: []const u8, allow_leading_ws: bool) Allocator.Error!Value {
    if (ctx.raw_value) |rv| {
        if (rv == .array or rv == .object) return rv;
    }
    if (try parseCollection(ctx.arena, value, allow_leading_ws, true)) |p| return p;
    return .{ .string = value };
}

/// Typed collection input; non-collection raw values pass through unchanged.
pub fn collectionInputValue(ctx: *Ctx, value: []const u8, allow_leading_ws: bool) Allocator.Error!Value {
    if (ctx.raw_value) |rv| {
        if (rv == .array or rv == .object) return rv;
        if (rv != .string) return rv;
    }
    if (try parseCollection(ctx.arena, value, allow_leading_ws, true)) |p| return p;
    return .{ .string = value };
}

/// Array input without coercing non-array JSON strings into typed values.
pub fn arrayInputValue(ctx: *Ctx, value: []const u8) Allocator.Error!Value {
    if (ctx.raw_value) |rv| {
        if (rv == .array) return rv;
        if (rv != .string) return rv;
    }
    if (try parseCollection(ctx.arena, js.trimStart(value), false, false)) |p| {
        _ = p;
        // reference parses the untrimmed string
        if (try parseCollection(ctx.arena, value, true, false)) |q| return q;
    }
    return .{ .string = value };
}

pub const StringMapper = *const fn (arena: Allocator, s: []const u8) Allocator.Error![]const u8;

/// Apply `f` to every string in a value (recursing arrays and objects).
pub fn mapStringValues(arena: Allocator, v: Value, f: StringMapper) Allocator.Error!Value {
    switch (v) {
        .string => |s| return .{ .string = try f(arena, s) },
        .array => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |item, i| out[i] = try mapStringValues(arena, item, f);
            return .{ .array = out };
        },
        .object => |o| {
            const n = try Object.create(arena);
            for (o.keys.items, o.vals.items) |k, val| try n.set(arena, k, try mapStringValues(arena, val, f));
            return .{ .object = n };
        },
        else => return v,
    }
}

pub const Property = jsops.Property;

/// Walk a dotted path through own properties; empty segments are rejected.
pub fn ownPropertyAtPath(arena: Allocator, v: Value, path: []const u8) Allocator.Error!Property {
    if (path.len == 0) return .{ .exists = false, .value = .undefined };
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |seg| if (seg.len == 0) return .{ .exists = false, .value = .undefined };
    var current = v;
    it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |seg| {
        const p = try jsops.ownPropertyStr(arena, current, seg);
        if (!p.exists) return p;
        current = p.value;
    }
    return .{ .exists = true, .value = current };
}

// ---- Unicode scalar helpers (strings are counted in code points) ----

/// Number of Unicode code points.
pub fn codePointLen(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// Byte offset of code point index `cp_index` (clamped to the length).
pub fn byteOffsetOfCodePoint(s: []const u8, cp_index: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (n == cp_index) return i;
        i += js.decodeAt(s, i).len;
        n += 1;
    }
    return s.len;
}

/// Substring by code point range `[from, to)`.
pub fn substrCodePoints(s: []const u8, from: usize, to: usize) []const u8 {
    const a = byteOffsetOfCodePoint(s, from);
    const b = byteOffsetOfCodePoint(s, to);
    return s[a..@max(a, b)];
}
