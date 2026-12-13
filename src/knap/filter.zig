//! Filter interface and registry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const limits = @import("limits.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;

pub const ParamValidation = struct {
    valid: bool = true,
    err: ?[]const u8 = null,
};

pub const ParamValidator = *const fn (arena: Allocator, param: ?[]const u8) Allocator.Error!ParamValidation;

pub const PendingWarning = struct {
    message: []const u8,
    code: errors.WarningCode = .FILTER_WARNING,
};

/// Everything a filter can see while it runs.
pub const Ctx = struct {
    arena: Allocator,
    variables: *Object,
    /// The value before it was serialised to the filter's string input (null: absent).
    raw_value: ?Value = null,
    /// Evaluated arguments before serialisation into the parameter string.
    raw_arguments: ?[]const Value = null,
    allow_regex: bool = true,
    /// `Filter.user` of the filter being called (host filters keep their state here).
    user: ?*anyopaque = null,
    budget: *limits.Budget,
    diag: *errors.Runtime,
    warnings: *std.ArrayList(PendingWarning),

    /// Throw a TemplateRuntimeError.
    pub fn raise(c: *Ctx, code: errors.ErrorCode, message: []const u8) errors.Err {
        c.diag.* = .{ .code = code, .message = message };
        return error.Runtime;
    }

    /// Throw a plain error; the engine reports it as `Filter "name" failed: message`.
    pub fn fail(c: *Ctx, message: []const u8) errors.Err {
        c.diag.* = .{ .code = .FILTER_ERROR, .message = message, .generic = true };
        return error.Runtime;
    }

    pub fn failFmt(c: *Ctx, comptime fmt: []const u8, args: anytype) errors.Err {
        return c.fail(std.fmt.allocPrint(c.arena, fmt, args) catch return error.OutOfMemory);
    }

    pub fn warn(c: *Ctx, message: []const u8) Allocator.Error!void {
        try c.warnings.append(c.arena, .{ .message = message });
    }

    pub fn warnCode(c: *Ctx, code: errors.WarningCode, message: []const u8) Allocator.Error!void {
        try c.warnings.append(c.arena, .{ .message = message, .code = code });
    }

    pub fn checkValue(c: *Ctx, v: Value) errors.Err!void {
        try c.budget.value(v);
    }

    pub fn checkLength(c: *Ctx, len: usize) errors.Err!void {
        try c.budget.length(len);
    }
};

pub const FilterFn = *const fn (ctx: *Ctx, value: []const u8, param: ?[]const u8) errors.Err!Value;

pub const Filter = struct {
    func: FilterFn,
    validate: ?ParamValidator = null,
    example: ?[]const u8 = null,
    /// Opaque host state, handed to `func` as `Ctx.user`.
    user: ?*anyopaque = null,
};

/// Insertion-ordered, like the reference's filter object.
pub const Registry = std.StringArrayHashMapUnmanaged(Filter);
