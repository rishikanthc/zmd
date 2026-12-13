//! Template engine — port of src/engine.ts (synchronous).

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const limits_mod = @import("limits.zig");
const parser = @import("parser.zig");
const filter_mod = @import("filter.zig");
const render_mod = @import("render.zig");
const validate = @import("validate.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;

pub const Input = struct {
    /// Must be an object; anything else renders with no variables.
    variables: Value,
    resolver: ?render_mod.Resolver = null,
};

pub const RenderOptions = struct {
    trim_output: bool = false,
    limits: limits_mod.Overrides = .{},
};

pub const Result = struct {
    output: []const u8,
    errors: []errors.TemplateError,
    warnings: []errors.TemplateWarning,
};

pub const Engine = struct {
    registry: *const filter_mod.Registry,
    limits: limits_mod.Overrides = .{},
    /// False makes `split` literal and disables regex replacements.
    allow_regex: bool = true,

    pub fn parse(e: *const Engine, arena: Allocator, template: []const u8) Allocator.Error!parser.Result {
        return parser.parse(arena, template, e.limits);
    }

    /// Parse errors, or unknown filters / invalid filter arguments.
    pub fn validateTemplate(e: *const Engine, arena: Allocator, template: []const u8) Allocator.Error![]errors.TemplateError {
        const parsed = try e.parse(arena, template);
        var out: std.ArrayList(errors.TemplateError) = .empty;
        try appendParserErrors(arena, &out, parsed.errors);
        if (out.items.len == 0) {
            const v = try validate.validateFilters(arena, parsed.ast, e.registry);
            try appendParserErrors(arena, &out, v);
        }
        return out.items;
    }

    pub fn render(e: *const Engine, arena: Allocator, template: []const u8, input: Input, options: RenderOptions) Allocator.Error!Result {
        const merged = e.limits.merge(options.limits);
        const parsed = try parser.parse(arena, template, merged);
        var errs: std.ArrayList(errors.TemplateError) = .empty;
        try appendParserErrors(arena, &errs, parsed.errors);
        if (errs.items.len > 0) return .{ .output = "", .errors = errs.items, .warnings = &.{} };

        const lim = switch (limits_mod.resolve(merged)) {
            .ok => |l| l,
            .invalid => unreachable, // parse() already rejected invalid limits
        };
        var diag: errors.Runtime = .{};
        var budget = limits_mod.Budget.init(arena, lim, &diag);

        const validation = try validate.validateFilters(arena, parsed.ast, e.registry);
        try appendParserErrors(arena, &errs, validation);

        const vars: *Object = switch (input.variables) {
            .object => |o| try render_mod.cloneObject(arena, o),
            else => try Object.create(arena),
        };
        const rendered = try render_mod.renderAst(arena, parsed.ast, vars, e.registry, input.resolver, .{ .trim_output = options.trim_output }, &budget, &diag, e.allow_regex);
        try errs.appendSlice(arena, rendered.errors);
        return .{ .output = rendered.output, .errors = errs.items, .warnings = rendered.warnings };
    }
};

fn appendParserErrors(arena: Allocator, out: *std.ArrayList(errors.TemplateError), src: []const parser.ParserError) Allocator.Error!void {
    for (src) |p| try out.append(arena, .{ .message = p.message, .line = p.line, .column = p.column, .code = p.code orelse .PARSE_ERROR });
}
