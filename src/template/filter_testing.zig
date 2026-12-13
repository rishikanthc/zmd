//! Test helper for calling a filter directly, like the reference's unit tests do
//! (`upper('x')`, `slice('[1,2,3]', '1')`, ...).

const std = @import("std");
const filter = @import("filter.zig");
const errors = @import("errors.zig");
const limits = @import("limits.zig");
const value_mod = @import("value.zig");
const json = @import("json.zig");
const Value = value_mod.Value;

pub const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    diag: errors.Runtime = .{},
    budget: limits.Budget = undefined,
    variables: *value_mod.Object = undefined,
    warnings: std.ArrayList(filter.PendingWarning) = .empty,

    /// Heap-allocate so internal pointers stay valid: `var h = try Harness.create(); defer h.destroy();`
    pub fn create() !*Harness {
        const h = try std.testing.allocator.create(Harness);
        h.* = .{ .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator) };
        const a = h.arena_state.allocator();
        h.budget = limits.Budget.init(a, .{}, &h.diag);
        h.variables = try value_mod.Object.create(a);
        return h;
    }

    pub fn destroy(h: *Harness) void {
        h.arena_state.deinit();
        std.testing.allocator.destroy(h);
    }

    pub fn arena(h: *Harness) std.mem.Allocator {
        return h.arena_state.allocator();
    }

    /// Call `f` as the engine would. `raw` is the pre-serialisation value
    /// (null = no context, like calling the filter without one).
    pub fn call(h: *Harness, f: filter.FilterFn, input: []const u8, param: ?[]const u8, raw: ?Value) errors.Err!Value {
        var ctx: filter.Ctx = .{
            .arena = h.arena(),
            .variables = h.variables,
            .raw_value = raw,
            .budget = &h.budget,
            .diag = &h.diag,
            .warnings = &h.warnings,
        };
        return f(&ctx, input, param);
    }

    /// Parse JSON text into a Value (for building expected values and raw inputs).
    pub fn parseJson(h: *Harness, text: []const u8) !Value {
        return json.parse(h.arena(), text);
    }

    /// `JSON.stringify(v)` of a result, for easy comparison.
    pub fn toJson(h: *Harness, v: Value) ![]const u8 {
        return (try json.stringify(h.arena(), v, "")) orelse "undefined";
    }

    /// Call and compare the result's JSON text with `expected_json`.
    pub fn expectJson(h: *Harness, f: filter.FilterFn, input: []const u8, param: ?[]const u8, raw: ?Value, expected_json: []const u8) !void {
        const v = try h.call(f, input, param, raw);
        try std.testing.expectEqualStrings(expected_json, try h.toJson(v));
    }

    /// Call and compare a string result exactly.
    pub fn expectString(h: *Harness, f: filter.FilterFn, input: []const u8, param: ?[]const u8, expected: []const u8) !void {
        const v = try h.call(f, input, param, null);
        try std.testing.expect(v == .string);
        try std.testing.expectEqualStrings(expected, v.string);
    }
};
