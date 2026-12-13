//! JavaScript coercion and comparison semantics over `Value`
//! (String(), ==, <, truthiness, own-property reads).

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const json = @import("json.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;

/// `String(v)`.
pub fn toString(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    switch (v) {
        .undefined => return "undefined",
        .null => return "null",
        .bool => |b| return if (b) "true" else "false",
        .number => |n| return js.numberToString(arena, n),
        .string => |s| return s,
        .array => |items| {
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                if (item.isNullish()) continue;
                try out.appendSlice(arena, try toString(arena, item));
            }
            return out.items;
        },
        .object => return "[object Object]",
    }
}

/// `typeof v` (null is "object", arrays are "object").
pub fn typeOf(v: Value) []const u8 {
    return switch (v) {
        .undefined => "undefined",
        .null, .array, .object => "object",
        .bool => "boolean",
        .number => "number",
        .string => "string",
    };
}

fn isObjectLike(v: Value) bool {
    return v == .array or v == .object;
}

/// ToPrimitive (default hint) for the value kinds we have.
fn toPrimitive(arena: Allocator, v: Value) Allocator.Error!Value {
    if (isObjectLike(v)) return .{ .string = try toString(arena, v) };
    return v;
}

pub fn toNumber(arena: Allocator, v: Value) Allocator.Error!f64 {
    return switch (v) {
        .undefined => std.math.nan(f64),
        .null => 0,
        .bool => |b| if (b) 1 else 0,
        .number => |n| n,
        .string => |s| js.stringToNumber(s),
        .array, .object => js.stringToNumber(try toString(arena, v)),
    };
}

fn sameReference(a: Value, b: Value) bool {
    return switch (a) {
        .array => |x| b == .array and x.ptr == b.array.ptr and x.len == b.array.len,
        .object => |x| b == .object and x == b.object,
        else => false,
    };
}

/// `a == b`.
pub fn looseEquals(arena: Allocator, a: Value, b: Value) Allocator.Error!bool {
    const ta = std.meta.activeTag(a);
    const tb = std.meta.activeTag(b);
    if (ta == tb) {
        return switch (a) {
            .undefined, .null => true,
            .bool => |x| x == b.bool,
            .number => |x| x == b.number,
            .string => |x| std.mem.eql(u8, x, b.string),
            .array, .object => sameReference(a, b),
        };
    }
    if (isObjectLike(a) and isObjectLike(b)) return false; // array vs object: distinct references
    if (a.isNullish() or b.isNullish()) return a.isNullish() and b.isNullish();
    if (a == .number and b == .string) return a.number == js.stringToNumber(b.string);
    if (a == .string and b == .number) return js.stringToNumber(a.string) == b.number;
    if (a == .bool) return looseEquals(arena, .{ .number = if (a.bool) 1 else 0 }, b);
    if (b == .bool) return looseEquals(arena, a, .{ .number = if (b.bool) 1 else 0 });
    if (isObjectLike(a)) return looseEquals(arena, try toPrimitive(arena, a), b);
    if (isObjectLike(b)) return looseEquals(arena, a, try toPrimitive(arena, b));
    return false;
}

const Units = struct {
    s: []const u8,
    i: usize = 0,
    low: ?u16 = null,

    fn next(u: *Units) ?u16 {
        if (u.low) |l| {
            u.low = null;
            return l;
        }
        if (u.i >= u.s.len) return null;
        const d = js.decodeAt(u.s, u.i);
        u.i += d.len;
        if (d.cp >= 0x10000) {
            const v = d.cp - 0x10000;
            u.low = @intCast(0xDC00 + (v & 0x3FF));
            return @intCast(0xD800 + (v >> 10));
        }
        return @intCast(d.cp);
    }
};

/// Compare as UTF-16 code unit sequences (JavaScript string ordering).
pub fn compareStrings(a: []const u8, b: []const u8) std.math.Order {
    var ua: Units = .{ .s = a };
    var ub: Units = .{ .s = b };
    while (true) {
        const x = ua.next();
        const y = ub.next();
        if (x == null and y == null) return .eq;
        if (x == null) return .lt;
        if (y == null) return .gt;
        if (x.? != y.?) return std.math.order(x.?, y.?);
    }
}

/// Abstract relational comparison `a < b`; null means undefined (NaN involved).
fn lessThan(arena: Allocator, a: Value, b: Value) Allocator.Error!?bool {
    const pa = try toPrimitive(arena, a);
    const pb = try toPrimitive(arena, b);
    if (pa == .string and pb == .string) return compareStrings(pa.string, pb.string) == .lt;
    const na = try toNumber(arena, pa);
    const nb = try toNumber(arena, pb);
    if (std.math.isNan(na) or std.math.isNan(nb)) return null;
    return na < nb;
}

pub fn gt(arena: Allocator, a: Value, b: Value) Allocator.Error!bool {
    return (try lessThan(arena, b, a)) orelse false;
}
pub fn lt(arena: Allocator, a: Value, b: Value) Allocator.Error!bool {
    return (try lessThan(arena, a, b)) orelse false;
}
pub fn gte(arena: Allocator, a: Value, b: Value) Allocator.Error!bool {
    const r = try lessThan(arena, a, b);
    return if (r) |x| !x else false;
}
pub fn lte(arena: Allocator, a: Value, b: Value) Allocator.Error!bool {
    const r = try lessThan(arena, b, a);
    return if (r) |x| !x else false;
}

/// Template truthiness (note: NaN is truthy here, unlike JavaScript's own).
pub fn isTruthy(v: Value) bool {
    return switch (v) {
        .undefined, .null => false,
        .string => |s| s.len != 0,
        .number => |n| n != 0,
        .bool => |b| b,
        .array => |a| a.len != 0,
        .object => true,
    };
}

/// `String.prototype.toLowerCase` — ASCII and Latin/Greek/Cyrillic simple
/// mappings via Zig's Unicode tables are not available, so only ASCII folds.
pub fn lowerAscii(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    return std.ascii.allocLowerString(arena, s);
}

pub const Property = struct { exists: bool, value: Value };
const absent: Property = .{ .exists = false, .value = .undefined };

/// `ownProperty(value, key)`: own data properties only; keys must be string or number.
pub fn ownProperty(arena: Allocator, v: Value, key: Value) Allocator.Error!Property {
    if (v.isNullish()) return absent;
    const k: []const u8 = switch (key) {
        .string => |s| s,
        .number => |n| try js.numberToString(arena, n),
        else => return absent,
    };
    return ownPropertyStr(arena, v, k);
}

pub fn ownPropertyStr(arena: Allocator, v: Value, k: []const u8) Allocator.Error!Property {
    switch (v) {
        .object => |o| {
            if (o.get(k)) |x| return .{ .exists = true, .value = x };
            return absent;
        },
        .array => |items| {
            if (std.mem.eql(u8, k, "length")) return .{ .exists = true, .value = .{ .number = @floatFromInt(items.len) } };
            if (value_mod.arrayIndex(k)) |i| if (i < items.len) return .{ .exists = true, .value = items[i] };
            return absent;
        },
        .string => |s| {
            if (std.mem.eql(u8, k, "length")) return .{ .exists = true, .value = .{ .number = @floatFromInt(js.utf16Len(s)) } };
            if (value_mod.arrayIndex(k)) |i| {
                if (try unitAt(arena, s, i)) |u| return .{ .exists = true, .value = .{ .string = u } };
            }
            return absent;
        },
        else => return absent,
    }
}

/// The single UTF-16 code unit at index `i`, as a WTF-8 string.
pub fn unitAt(arena: Allocator, s: []const u8, i: usize) Allocator.Error!?[]const u8 {
    var u: Units = .{ .s = s };
    var n: usize = 0;
    while (u.next()) |unit| : (n += 1) {
        if (n == i) {
            var out: std.ArrayList(u8) = .empty;
            try js.appendCodePoint(arena, &out, unit);
            return out.items;
        }
    }
    return null;
}

/// `parseInt(s, 10)`; null for NaN.
pub fn parseInt10(s: []const u8) ?f64 {
    const t = js.trimStart(s);
    var i: usize = 0;
    var neg = false;
    if (i < t.len and (t[i] == '+' or t[i] == '-')) {
        neg = t[i] == '-';
        i += 1;
    }
    const start = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == start) return null;
    const v = std.fmt.parseFloat(f64, t[start..i]) catch return null;
    return if (neg) -v else v;
}

test "loose equality and ordering" {
    const t = std.testing;
    var as = std.heap.ArenaAllocator.init(t.allocator);
    defer as.deinit();
    const a = as.allocator();
    try t.expect(try looseEquals(a, .null, .undefined));
    try t.expect(!(try looseEquals(a, .null, .{ .number = 0 })));
    try t.expect(try looseEquals(a, .{ .string = "1" }, .{ .number = 1 }));
    try t.expect(try looseEquals(a, .{ .bool = true }, .{ .number = 1 }));
    try t.expect(try looseEquals(a, .{ .string = "" }, .{ .number = 0 }));
    try t.expect(!(try looseEquals(a, .{ .string = "a" }, .{ .string = "b" })));
    try t.expect(try gt(a, .{ .string = "b" }, .{ .string = "a" }));
    try t.expect(try gt(a, .{ .string = "10" }, .{ .number = 9 }));
    try t.expect(!(try gt(a, .{ .string = "abc" }, .{ .number = 1 })));
    try t.expect(!(try lte(a, .undefined, .{ .number = 1 })));
    try t.expect(compareStrings("\u{FFFF}", "\u{10000}") == .gt); // UTF-16: 0xFFFF > 0xD800
}
