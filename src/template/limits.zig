//! Render limits — port of src/limits.ts (the budget lives in render.zig).

const std = @import("std");

pub const Limits = struct {
    max_template_length: u64 = 1_000_000,
    max_output_length: u64 = 5_000_000,
    max_value_length: u64 = 5_000_000,
    max_operations: u64 = 100_000,
    max_depth: u64 = 100,
};

/// User-supplied overrides. Values are f64 so the same validation as the
/// reference (`Number.isSafeInteger`, ≥ 1, maxDepth ≤ 256) applies.
pub const Overrides = struct {
    max_template_length: ?f64 = null,
    max_output_length: ?f64 = null,
    max_value_length: ?f64 = null,
    max_operations: ?f64 = null,
    max_depth: ?f64 = null,

    /// Later overrides win (`{ ...engine.limits, ...render.limits }`).
    pub fn merge(base: Overrides, over: Overrides) Overrides {
        return .{
            .max_template_length = over.max_template_length orelse base.max_template_length,
            .max_output_length = over.max_output_length orelse base.max_output_length,
            .max_value_length = over.max_value_length orelse base.max_value_length,
            .max_operations = over.max_operations orelse base.max_operations,
            .max_depth = over.max_depth orelse base.max_depth,
        };
    }
};

pub const Resolved = union(enum) {
    ok: Limits,
    /// Name of the first invalid limit, e.g. "maxDepth".
    invalid: []const u8,
};

fn isSafeInteger(v: f64) bool {
    return std.math.isFinite(v) and @floor(v) == v and @abs(v) <= 9007199254740991;
}

pub fn resolve(o: Overrides) Resolved {
    const d: Limits = .{};
    const names = [_][]const u8{ "maxTemplateLength", "maxOutputLength", "maxValueLength", "maxOperations", "maxDepth" };
    const vals = [_]f64{
        o.max_template_length orelse @floatFromInt(d.max_template_length),
        o.max_output_length orelse @floatFromInt(d.max_output_length),
        o.max_value_length orelse @floatFromInt(d.max_value_length),
        o.max_operations orelse @floatFromInt(d.max_operations),
        o.max_depth orelse @floatFromInt(d.max_depth),
    };
    for (names, vals) |name, v| {
        if (!isSafeInteger(v) or v < 1 or (std.mem.eql(u8, name, "maxDepth") and v > 256)) return .{ .invalid = name };
    }
    return .{ .ok = .{
        .max_template_length = @intFromFloat(vals[0]),
        .max_output_length = @intFromFloat(vals[1]),
        .max_value_length = @intFromFloat(vals[2]),
        .max_operations = @intFromFloat(vals[3]),
        .max_depth = @intFromFloat(vals[4]),
    } };
}

const errors = @import("errors.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;

/// One budget is shared by every branch, loop and filter of a render.
/// Lengths are measured in bytes (see docs/template-divergences.md).
pub const Budget = struct {
    limits: Limits,
    operations: u64 = 0,
    diag: *errors.Runtime,
    arena: std.mem.Allocator,

    pub fn init(arena: std.mem.Allocator, limits: Limits, diag: *errors.Runtime) Budget {
        return .{ .limits = limits, .diag = diag, .arena = arena };
    }

    fn exceeded(b: *Budget, name: []const u8) errors.Err {
        b.diag.* = .{
            .code = .LIMIT_EXCEEDED,
            .message = std.fmt.allocPrint(b.arena, "Template exceeded {s}", .{name}) catch return error.OutOfMemory,
        };
        return error.Runtime;
    }

    pub fn step(b: *Budget) errors.Err!void {
        b.operations += 1;
        if (b.operations > b.limits.max_operations) return b.exceeded("maxOperations");
    }

    pub fn output(b: *Budget, len: usize) errors.Err!void {
        if (len > b.limits.max_output_length) return b.exceeded("maxOutputLength");
    }

    pub fn length(b: *Budget, len: usize) errors.Err!void {
        if (len > b.limits.max_value_length) return b.exceeded("maxValueLength");
    }

    const Pending = struct { v: Value, depth: u64 };

    /// Walk a value, charging operations, depth and size (repeated references count each time).
    pub fn value(b: *Budget, root: Value) errors.Err!void {
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(b.arena);
        try pending.append(b.arena, .{ .v = root, .depth = 0 });
        var size: u64 = 0;
        var entries: u64 = 0;
        while (pending.items.len > 0) {
            try b.step();
            const cur = pending.pop().?;
            entries += 1;
            if (entries > b.limits.max_operations) return b.exceeded("maxOperations");
            if (cur.depth > b.limits.max_depth) return b.exceeded("maxDepth");
            switch (cur.v) {
                .string => |s| size += s.len,
                .array => |items| {
                    for (items, 0..) |item, i| {
                        size += digits(i) + 4;
                        if (pending.items.len + entries >= b.limits.max_operations) return b.exceeded("maxOperations");
                        try pending.append(b.arena, .{ .v = item, .depth = cur.depth + 1 });
                    }
                },
                .object => |o| {
                    for (o.keys.items, o.vals.items) |k, v| {
                        size += k.len + 4;
                        if (pending.items.len + entries >= b.limits.max_operations) return b.exceeded("maxOperations");
                        try pending.append(b.arena, .{ .v = v, .depth = cur.depth + 1 });
                    }
                },
                else => size += 8,
            }
            if (size > b.limits.max_value_length) return b.exceeded("maxValueLength");
        }
    }
};

fn digits(n: usize) usize {
    var d: usize = 1;
    var x = n;
    while (x >= 10) : (x /= 10) d += 1;
    return d;
}
