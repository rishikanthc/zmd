//! Dynamic template values (the JavaScript `unknown` of the reference).
//!
//! Everything is allocated from a caller-supplied arena and never freed
//! individually. Objects keep JavaScript property order: array-index keys
//! ascending first, then the rest in insertion order.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    undefined,
    null,
    bool: bool,
    number: f64,
    /// WTF-8.
    string: []const u8,
    array: []const Value,
    object: *Object,

    pub fn str(s: []const u8) Value {
        return .{ .string = s };
    }
    pub fn num(n: f64) Value {
        return .{ .number = n };
    }
    pub fn isNullish(v: Value) bool {
        return v == .undefined or v == .null;
    }
};

pub const Object = struct {
    keys: std.ArrayList([]const u8) = .empty,
    vals: std.ArrayList(Value) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Number of leading array-index keys (kept sorted ascending).
    index_keys: u32 = 0,

    pub fn create(arena: Allocator) Allocator.Error!*Object {
        const o = try arena.create(Object);
        o.* = .{};
        return o;
    }

    pub fn len(o: *const Object) usize {
        return o.keys.items.len;
    }

    pub fn get(o: *const Object, key: []const u8) ?Value {
        const i = o.index.get(key) orelse return null;
        return o.vals.items[i];
    }

    pub fn has(o: *const Object, key: []const u8) bool {
        return o.index.contains(key);
    }

    /// Set `key`, keeping the original position when it already exists.
    pub fn set(o: *Object, arena: Allocator, key: []const u8, val: Value) Allocator.Error!void {
        if (o.index.get(key)) |i| {
            o.vals.items[i] = val;
            return;
        }
        if (arrayIndex(key)) |n| {
            // Find the insertion point among the sorted leading index keys.
            var pos: u32 = 0;
            while (pos < o.index_keys and arrayIndex(o.keys.items[pos]).? < n) pos += 1;
            try o.keys.insert(arena, pos, key);
            try o.vals.insert(arena, pos, val);
            o.index_keys += 1;
            if (pos + 1 == o.keys.items.len) {
                try o.index.put(arena, key, pos);
            } else {
                var j: u32 = pos;
                while (j < o.keys.items.len) : (j += 1) try o.index.put(arena, o.keys.items[j], j);
            }
            return;
        }
        const i: u32 = @intCast(o.keys.items.len);
        try o.keys.append(arena, key);
        try o.vals.append(arena, val);
        try o.index.put(arena, key, i);
    }
};

/// Canonical array index (0 … 2^32−2) as a number, else null.
pub fn arrayIndex(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var n: u64 = 0;
    for (key) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    if (n > 4294967294) return null;
    return @intCast(n);
}

test "object keeps JS property order" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const o = try Object.create(a);
    try o.set(a, "b", .null);
    try o.set(a, "10", .null);
    try o.set(a, "a", .null);
    try o.set(a, "2", .null);
    try o.set(a, "01", .null);
    try o.set(a, "b", .undefined);
    const want = [_][]const u8{ "2", "10", "b", "a", "01" };
    for (want, o.keys.items) |w, k| try t.expectEqualStrings(w, k);
    try t.expect(o.get("b").? == .undefined);
    try t.expectEqual(@as(usize, 5), o.len());
    try t.expect(o.get("10") != null);
}

/// Deep structural equality; object key order is ignored.
pub fn eql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .undefined, .null => true,
        .bool => |x| x == b.bool,
        .number => |x| x == b.number or (std.math.isNan(x) and std.math.isNan(b.number)),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (x.len != b.array.len) break :blk false;
            for (x, b.array) |p, q| if (!eql(p, q)) break :blk false;
            break :blk true;
        },
        .object => |x| blk: {
            const y = b.object;
            if (x.len() != y.len()) break :blk false;
            for (x.keys.items, x.vals.items) |k, v| {
                const o = y.get(k) orelse break :blk false;
                if (!eql(v, o)) break :blk false;
            }
            break :blk true;
        },
    };
}
