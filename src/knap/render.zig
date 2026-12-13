//! Renderer — port of src/renderer.ts plus the filter-application half of src/engine.ts.
//!
//! The reference is asynchronous; this port is synchronous and host variable
//! lookups go through `Resolver`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const json = @import("json.zig");
const ast = @import("ast.zig");
const errors = @import("errors.zig");
const limits_mod = @import("limits.zig");
const filter_mod = @import("filter.zig");
const jsops = @import("jsops.zig");
const value_mod = @import("value.zig");
const validate = @import("validate.zig");

const Value = value_mod.Value;
const Object = value_mod.Object;
const Expr = ast.Expr;
const Node = ast.Node;
const Err = errors.Err;

pub const ResolveResult = union(enum) { ok: Value, err: []const u8 };

/// Host hook for names not found in the variables.
pub const Resolver = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, arena: Allocator, name: []const u8, variables: *Object) ResolveResult,
};

pub const Options = struct {
    trim_output: bool = false,
};

pub const Output = struct {
    output: []const u8,
    errors: []errors.TemplateError,
    warnings: []errors.TemplateWarning,
};

const Env = struct {
    arena: Allocator,
    registry: *const filter_mod.Registry,
    resolver: ?Resolver,
    budget: *limits_mod.Budget,
    errs: std.ArrayList(errors.TemplateError) = .empty,
    warnings: std.ArrayList(errors.TemplateWarning) = .empty,
    warning_keys: std.StringHashMapUnmanaged(void) = .empty,
    allow_regex: bool,
    diag: *errors.Runtime,
};

const Frame = struct {
    env: *Env,
    vars: *Object,
    pending_trim_right: bool = false,
};

/// Render an AST. `variables` is mutated by `{% set %}`, so pass a copy.
pub fn renderAst(
    arena: Allocator,
    nodes: []const Node,
    variables: *Object,
    registry: *const filter_mod.Registry,
    resolver: ?Resolver,
    options: Options,
    budget: *limits_mod.Budget,
    diag: *errors.Runtime,
    allow_regex: bool,
) Allocator.Error!Output {
    var env: Env = .{
        .arena = arena,
        .registry = registry,
        .resolver = resolver,
        .budget = budget,
        .allow_regex = allow_regex,
        .diag = diag,
    };
    var frame: Frame = .{ .env = &env, .vars = variables };

    const result = renderTop(&frame, nodes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Runtime => {
            // Only limit errors escape the per-node handlers.
            try env.errs.append(arena, .{
                .message = diag.message,
                .code = diag.code,
                .line = diag.line orelse 1,
                .column = diag.column orelse 1,
            });
            return .{ .output = "", .errors = env.errs.items, .warnings = env.warnings.items };
        },
    };
    var out = result;
    if (options.trim_output) out = js.trim(out);
    return .{ .output = out, .errors = env.errs.items, .warnings = env.warnings.items };
}

fn renderTop(f: *Frame, nodes: []const Node) Err![]const u8 {
    try f.env.budget.value(.{ .object = f.vars });
    var out: std.ArrayList(u8) = .empty;
    for (nodes) |*n| {
        const node_out = try renderNode(f, n);
        try appendNodeOutput(f, &out, node_out, n);
    }
    return out.items;
}

fn renderNodes(f: *Frame, nodes: []const Node) Err![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (nodes) |*n| {
        const node_out = try renderNode(f, n);
        try appendNodeOutput(f, &out, node_out, n);
    }
    return out.items;
}

fn trimsLeft(n: *const Node) bool {
    return switch (n.data) {
        .text => false,
        .variable => |v| v.trim_left,
        .@"if" => |i| i.trim_left,
        .@"for" => |x| x.trim_left,
        .set => |s| s.trim_left,
    };
}

fn appendNodeOutput(f: *Frame, out: *std.ArrayList(u8), node_out: []const u8, n: *const Node) Err!void {
    try f.env.budget.output(out.items.len + node_out.len);
    if (trimsLeft(n) and out.items.len > 0) out.shrinkRetainingCapacity(trimTrailingWhitespace(out.items).len);
    if (f.pending_trim_right and node_out.len > 0) {
        try out.appendSlice(f.env.arena, trimLeadingWhitespace(node_out));
        f.pending_trim_right = false;
    } else try out.appendSlice(f.env.arena, node_out);
}

/// `/[\t ]*\r?\n?$/` removal.
pub fn trimTrailingWhitespace(s: []const u8) []const u8 {
    var end = s.len;
    if (end > 0 and s[end - 1] == '\n') end -= 1;
    if (end > 0 and s[end - 1] == '\r') end -= 1;
    while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;
    return s[0..end];
}

/// `/^[\t ]*\r?\n?/` removal.
pub fn trimLeadingWhitespace(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    if (i < s.len and s[i] == '\r') i += 1;
    if (i < s.len and s[i] == '\n') i += 1;
    return s[i..];
}

// ---------------------------------------------------------------------------
// Error handling
// ---------------------------------------------------------------------------

/// Record a non-limit runtime error from `diag`; limit errors keep propagating.
fn recordError(f: *Frame, line: u32, column: u32) Err!void {
    const d = f.env.diag.*;
    if (d.code == .LIMIT_EXCEEDED) return error.Runtime;
    try f.env.errs.append(f.env.arena, .{
        .message = d.message,
        .line = d.line orelse line,
        .column = d.column orelse column,
        .code = d.code,
    });
}

fn pushError(f: *Frame, line: u32, column: u32, code: errors.ErrorCode, message: []const u8) Allocator.Error!void {
    try f.env.errs.append(f.env.arena, .{ .message = message, .line = line, .column = column, .code = code });
}

// ---------------------------------------------------------------------------
// Nodes
// ---------------------------------------------------------------------------

fn renderNode(f: *Frame, n: *const Node) Err![]const u8 {
    try f.env.budget.step();
    switch (n.data) {
        .text => |t| {
            if (f.pending_trim_right) {
                f.pending_trim_right = false;
                return trimLeadingWhitespace(t);
            }
            return t;
        },
        .variable => |v| return renderVariable(f, n, v),
        .@"if" => |i| return renderIf(f, n, i),
        .@"for" => |x| return renderFor(f, n, x),
        .set => |s| return renderSet(f, n, s),
    }
}

fn renderVariable(f: *Frame, n: *const Node, v: Node.Variable) Err![]const u8 {
    const r = blk: {
        const value = evaluate(f, v.expression) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Runtime => {
                try recordError(f, n.line, n.column);
                return "";
            },
        };
        break :blk valueToString(f, value) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Runtime => {
                try recordError(f, n.line, n.column);
                return "";
            },
        };
    };
    if (v.trim_right) f.pending_trim_right = true;
    return r;
}

fn renderIf(f: *Frame, n: *const Node, i: Node.If) Err![]const u8 {
    return renderIfInner(f, i) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Runtime => {
            try recordError(f, n.line, n.column);
            return "";
        },
    };
}

fn renderIfInner(f: *Frame, i: Node.If) Err![]const u8 {
    const cond = try evaluate(f, i.condition);
    if (jsops.isTruthy(cond)) {
        const r = try renderNodes(f, i.consequent);
        if (i.trim_right) f.pending_trim_right = true;
        return r;
    }
    for (i.elseifs) |e| {
        const v = try evaluate(f, e.condition);
        if (jsops.isTruthy(v)) {
            const r = try renderNodes(f, e.body);
            if (i.trim_right) f.pending_trim_right = true;
            return r;
        }
    }
    if (i.alternate) |alt| {
        const r = try renderNodes(f, alt);
        if (i.trim_right) f.pending_trim_right = true;
        return r;
    }
    if (i.trim_right) f.pending_trim_right = true;
    return "";
}

fn renderFor(f: *Frame, n: *const Node, x: Node.For) Err![]const u8 {
    return renderForInner(f, n, x) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Runtime => {
            try recordError(f, n.line, n.column);
            return "";
        },
    };
}

fn renderForInner(f: *Frame, n: *const Node, x: Node.For) Err![]const u8 {
    const arena = f.env.arena;
    const iterable = try evaluate(f, x.iterable);
    if (iterable.isNullish()) {
        if (x.trim_right) f.pending_trim_right = true;
        return "";
    }

    var items: ?[]const Value = null;
    switch (iterable) {
        .array => |a| items = a,
        .string => |s| {
            // A JSON array in a string (e.g. from `split`) iterates like the array.
            if (json.parse(arena, s)) |parsed| {
                if (parsed == .array) items = parsed.array;
            } else |_| {}
        },
        else => {},
    }
    const list = items orelse {
        try pushError(f, n.line, n.column, .RENDER_ERROR, try std.fmt.allocPrint(arena, "For loop iterable is not an array: {s}", .{jsops.typeOf(iterable)}));
        if (x.trim_right) f.pending_trim_right = true;
        return "";
    };

    var results: std.ArrayList([]const u8) = .empty;
    var output_length: usize = 0;
    const index_key = try std.fmt.allocPrint(arena, "{s}_index", .{x.iterator});

    for (list, 0..) |item, i| {
        try f.env.budget.step();

        const loop = try Object.create(arena);
        try loop.set(arena, "index", .{ .number = @floatFromInt(i + 1) });
        try loop.set(arena, "index0", .{ .number = @floatFromInt(i) });
        try loop.set(arena, "first", .{ .bool = i == 0 });
        try loop.set(arena, "last", .{ .bool = i == list.len - 1 });
        try loop.set(arena, "length", .{ .number = @floatFromInt(list.len) });

        const vars = try cloneObject(arena, f.vars);
        try vars.set(arena, x.iterator, item);
        try vars.set(arena, index_key, .{ .number = @floatFromInt(i) });
        try vars.set(arena, "loop", .{ .object = loop });

        var loop_frame: Frame = .{ .env = f.env, .vars = vars, .pending_trim_right = f.pending_trim_right };
        const item_result = try renderNodes(&loop_frame, x.body);
        const result = trimLeadingWhitespace(item_result);
        if (result.len != 0) {
            const sep: usize = if (results.items.len > 0 and !std.mem.endsWith(u8, results.items[results.items.len - 1], "\n")) 1 else 0;
            output_length += result.len + sep;
            try f.env.budget.output(output_length);
            try results.append(arena, result);
        }
    }

    if (x.trim_right) f.pending_trim_right = true;

    var out: std.ArrayList(u8) = .empty;
    for (results.items, 0..) |r, idx| {
        if (idx == results.items.len - 1) {
            try out.appendSlice(arena, trimTrailingWhitespace(r));
        } else {
            try out.appendSlice(arena, r);
            if (!std.mem.endsWith(u8, r, "\n")) try out.append(arena, '\n');
        }
    }
    return out.items;
}

pub fn cloneObject(arena: Allocator, o: *const Object) Allocator.Error!*Object {
    const c = try Object.create(arena);
    try c.keys.appendSlice(arena, o.keys.items);
    try c.vals.appendSlice(arena, o.vals.items);
    c.index = try o.index.clone(arena);
    c.index_keys = o.index_keys;
    return c;
}

fn renderSet(f: *Frame, n: *const Node, s: Node.Set) Err![]const u8 {
    const r = blk: {
        const value = evaluate(f, s.value) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Runtime => {
                try recordError(f, n.line, n.column);
                return "";
            },
        };
        f.env.budget.value(value) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Runtime => {
                try recordError(f, n.line, n.column);
                return "";
            },
        };
        break :blk value;
    };
    try f.vars.set(f.env.arena, s.variable, r);
    if (s.trim_right) f.pending_trim_right = true;
    return "";
}

// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------

fn evaluate(f: *Frame, e: *const Expr) Err!Value {
    try f.env.budget.step();
    switch (e.data) {
        .literal => |l| return switch (l.value) {
            .string => |s| Value{ .string = s },
            .number => |x| Value{ .number = x },
            .boolean => |b| Value{ .bool = b },
            .null => Value.null,
        },
        .identifier => |id| return evalIdentifier(f, id.name),
        .binary => |b| return evalBinary(f, b),
        .unary => |u| {
            const arg = try evaluate(f, u.argument);
            return .{ .bool = !jsops.isTruthy(arg) };
        },
        .filter => |fl| return evalFilter(f, e, fl),
        .group => |g| return evaluate(f, g),
        .member => |m| {
            const object = try evaluate(f, m.object);
            const property = try evaluate(f, m.property);
            if (object.isNullish()) return .undefined;
            return (try jsops.ownProperty(f.env.arena, object, property)).value;
        },
    }
}

fn evalIdentifier(f: *Frame, name: []const u8) Err!Value {
    const v = try resolveVariable(f.env.arena, f.vars, name);
    if (v != .undefined) return v;
    if (f.env.resolver) |r| {
        switch (r.func(r.ctx, f.env.arena, name, f.vars)) {
            .ok => |val| return val,
            .err => |msg| {
                f.env.diag.* = .{
                    .code = .RESOLVE_ERROR,
                    .message = try std.fmt.allocPrint(f.env.arena, "Could not resolve variable \"{s}\": {s}", .{ name, msg }),
                };
                return error.Runtime;
            },
        }
    }
    return .undefined;
}

fn evalBinary(f: *Frame, b: Expr.Binary) Err!Value {
    const arena = f.env.arena;
    if (b.op == .nullish) {
        const left = try evaluate(f, b.left);
        if (jsops.isTruthy(left)) return left;
        return evaluate(f, b.right);
    }
    const left = try evaluate(f, b.left);
    const right = try evaluate(f, b.right);
    return .{ .bool = switch (b.op) {
        .eq => try jsops.looseEquals(arena, left, right),
        .neq => !(try jsops.looseEquals(arena, left, right)),
        .gt => try jsops.gt(arena, left, right),
        .lt => try jsops.lt(arena, left, right),
        .gte => try jsops.gte(arena, left, right),
        .lte => try jsops.lte(arena, left, right),
        .contains => try evaluateContains(arena, left, right),
        .@"and" => jsops.isTruthy(left) and jsops.isTruthy(right),
        .@"or" => jsops.isTruthy(left) or jsops.isTruthy(right),
        .nullish => unreachable,
    } };
}

fn evaluateContains(arena: Allocator, left: Value, right: Value) Allocator.Error!bool {
    if (left.isNullish() or right.isNullish()) return false;
    switch (left) {
        .array => |items| {
            for (items) |item| {
                if (item == .string and right == .string) {
                    if (std.ascii.eqlIgnoreCase(item.string, right.string)) return true;
                } else if (try jsops.looseEquals(arena, item, right)) return true;
            }
            return false;
        },
        .string => |s| {
            const needle = if (right == .string) right.string else try jsops.toString(arena, right);
            const hay_l = try std.ascii.allocLowerString(arena, s);
            const needle_l = try std.ascii.allocLowerString(arena, needle);
            return std.mem.indexOf(u8, hay_l, needle_l) != null;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------------------
// Variable resolution
// ---------------------------------------------------------------------------

/// `{{key}}`, in `buf` when it fits (the common case: no allocation per lookup).
fn wrapKey(arena: Allocator, buf: []u8, key: []const u8) Allocator.Error![]const u8 {
    return std.fmt.bufPrint(buf, "{{{{{s}}}}}", .{key}) catch std.fmt.allocPrint(arena, "{{{{{s}}}}}", .{key});
}

fn resolveVariable(arena: Allocator, vars: *Object, name: []const u8) Allocator.Error!Value {
    const trimmed = js.trim(name);
    var buf: [128]u8 = undefined;
    const wrapped = try wrapKey(arena, &buf, trimmed);
    if (vars.get(wrapped)) |v| if (v != .undefined) return v;
    if (vars.get(trimmed)) |v| if (v != .undefined) return v;
    if (std.mem.indexOfScalar(u8, trimmed, '.') != null) return getNestedValue(arena, .{ .object = vars }, name);
    return .undefined;
}

fn getNestedValue(arena: Allocator, root: Value, dotted: []const u8) Allocator.Error!Value {
    var value = root;
    var it = std.mem.splitScalar(u8, dotted, '.');
    while (it.next()) |key| {
        if (value.isNullish()) return .undefined;

        if (std.mem.indexOfScalar(u8, key, '[') != null and std.mem.indexOfScalar(u8, key, ']') != null) {
            // /^([^\[]*)\[([^\]]+)\]/
            const lb = std.mem.indexOfScalar(u8, key, '[').?;
            const rb_rel = std.mem.indexOfScalar(u8, key[lb + 1 ..], ']');
            if (rb_rel != null and rb_rel.? >= 1) {
                const array_key = key[0..lb];
                const index_str = key[lb + 1 .. lb + 1 + rb_rel.?];
                const base = if (array_key.len > 0) (try jsops.ownPropertyStr(arena, value, array_key)).value else value;
                switch (base) {
                    .array => {
                        const idx = jsops.parseInt10(index_str);
                        const key_v: Value = if (idx) |i| .{ .number = i } else .{ .number = std.math.nan(f64) };
                        value = (try jsops.ownProperty(arena, base, key_v)).value;
                    },
                    .object => {
                        var k = index_str;
                        if (k.len > 0 and (k[0] == '"' or k[0] == '\'')) k = k[1..];
                        if (k.len > 0 and (k[k.len - 1] == '"' or k[k.len - 1] == '\'')) k = k[0 .. k.len - 1];
                        value = (try jsops.ownPropertyStr(arena, base, k)).value;
                    },
                    else => return .undefined,
                }
                continue;
            }
        }

        var buf: [128]u8 = undefined;
        const wrapped = try wrapKey(arena, &buf, key);
        const w = try jsops.ownPropertyStr(arena, value, wrapped);
        if (w.value != .undefined) {
            value = w.value;
        } else value = (try jsops.ownPropertyStr(arena, value, key)).value;
    }
    return value;
}

// ---------------------------------------------------------------------------
// Filters
// ---------------------------------------------------------------------------

fn isQuotedString(s: []const u8) bool {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and (s[s.len - 1] == '"' or s[s.len - 1] == '\'')) return true;
    return std.mem.indexOf(u8, s, "\":\"") != null or std.mem.indexOf(u8, s, "':'") != null;
}

/// `/\s*\w+\s*=>/` anywhere in `s`.
fn hasArrowParam(s: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, s, from, "=>")) |idx| {
        var j = idx;
        // skip whitespace backwards
        while (j > 0) {
            var st = j - 1;
            while (st > 0 and s[st] & 0xC0 == 0x80) st -= 1;
            const d = js.decodeAt(s, st);
            if (st + d.len != j or !js.isJsSpace(d.cp)) break;
            j = st;
        }
        if (j > 0 and isWordChar(s[j - 1])) return true;
        from = idx + 1;
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `/^[\w.:+\-*/]+$/`
fn isSimpleParam(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(isWordChar(c) or c == '.' or c == ':' or c == '+' or c == '-' or c == '*' or c == '/')) return false;
    }
    return true;
}

/// Format one evaluated argument into the legacy parameter string.
pub fn formatArg(arena: Allocator, a: Value) Allocator.Error![]const u8 {
    if (a == .string) {
        const s = a.string;
        if (isQuotedString(s)) return s;
        if (hasArrowParam(s)) return s;
        if (isSimpleParam(s)) return s;
        return std.fmt.allocPrint(arena, "\"{s}\"", .{s});
    }
    return jsops.toString(arena, a);
}

fn unwrapGroups(e: *const Expr) *const Expr {
    var cur = e;
    while (cur.data == .group) cur = cur.data.group;
    return cur;
}

pub fn isLiteralFilterArgument(e: *const Expr) bool {
    return switch (e.data) {
        .literal => true,
        .group => |g| isLiteralFilterArgument(g),
        else => false,
    };
}

fn evalFilter(f: *Frame, e: *const Expr, fl: Expr.Filter) Err!Value {
    const arena = f.env.arena;
    const value = try evaluate(f, fl.value);

    const args = try arena.alloc(Value, fl.args.len);
    for (fl.args, 0..) |arg, i| {
        var av = try evaluate(f, arg);
        if (av == .undefined and arg.data == .identifier) av = .{ .string = arg.data.identifier.name };
        try f.env.budget.value(av);
        args[i] = av;
    }
    const raw_args = try arena.alloc(Value, fl.args.len);
    for (fl.args, 0..) |arg, i| {
        const u = unwrapGroups(arg);
        raw_args[i] = if (u.data == .literal) (if (u.data.literal.unquoted) |q| Value{ .string = q } else args[i]) else args[i];
    }

    const string_value = try valueToString(f, value);

    var param: ?[]const u8 = null;
    if (args.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        for (args, 0..) |a, i| {
            if (i > 0) try buf.append(arena, ',');
            try buf.appendSlice(arena, try formatArg(arena, a));
        }
        param = buf.items;
    }

    if (param) |p| try f.env.budget.value(.{ .string = p }) else try f.env.budget.value(.undefined);

    var validate_resolved = false;
    for (fl.args) |a| {
        if (!isLiteralFilterArgument(a)) {
            validate_resolved = true;
            break;
        }
    }

    const result = try applyFilter(f, string_value, fl.name, param, e.line, e.column, value, raw_args, validate_resolved);
    try f.env.budget.value(result);
    return result;
}

/// Engine-side filter dispatch: parameter validation, warnings, error wrapping.
fn applyFilter(
    f: *Frame,
    string_value: []const u8,
    name: []const u8,
    param: ?[]const u8,
    line: u32,
    column: u32,
    raw_value: Value,
    raw_args: []const Value,
    validate_resolved: bool,
) Err!Value {
    const env = f.env;
    const arena = env.arena;
    const flt = env.registry.get(name) orelse return .{ .string = string_value };

    var pending: std.ArrayList(filter_mod.PendingWarning) = .empty;

    const call = blk: {
        if (validate_resolved) {
            if (flt.validate) |vf| {
                const vr = try vf(arena, param);
                if (!vr.valid) {
                    env.diag.* = .{
                        .code = .INVALID_FILTER_ARGUMENTS,
                        .message = try std.fmt.allocPrint(arena, "Filter \"{s}\" {s}", .{ name, vr.err orelse "has invalid arguments" }),
                    };
                    break :blk error.Runtime;
                }
            }
        }
        var ctx: filter_mod.Ctx = .{
            .arena = arena,
            .variables = f.vars,
            .raw_value = raw_value,
            .raw_arguments = raw_args,
            .allow_regex = env.allow_regex,
            .user = flt.user,
            .budget = env.budget,
            .diag = env.diag,
            .warnings = &pending,
        };
        const p: ?[]const u8 = if (param) |s| (if (s.len == 0) null else s) else null;
        const r = flt.func(&ctx, string_value, p) catch |e| break :blk e;
        env.budget.value(r) catch |e| break :blk e;
        break :blk r;
    };

    // Drain warnings (deduplicated by code, filter, position and message).
    for (pending.items) |w| {
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{d}\x00{d}\x00{s}", .{ @tagName(w.code), name, line, column, w.message });
        const gop = try env.warning_keys.getOrPut(arena, key);
        if (!gop.found_existing) {
            try env.warnings.append(arena, .{ .message = w.message, .line = line, .column = column, .code = w.code, .filter = name });
        }
    }

    if (call) |v| {
        return v;
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Runtime => {
            const d = env.diag.*;
            if (d.generic) {
                env.diag.* = .{
                    .code = .FILTER_ERROR,
                    .message = try std.fmt.allocPrint(arena, "Filter \"{s}\" failed: {s}", .{ name, d.message }),
                    .line = line,
                    .column = column,
                };
            } else {
                env.diag.* = .{ .code = d.code, .message = d.message, .line = d.line orelse line, .column = d.column orelse column };
            }
            return error.Runtime;
        },
    }
}

// ---------------------------------------------------------------------------
// Value → string
// ---------------------------------------------------------------------------

pub fn valueToString(f: *Frame, v: Value) Err![]const u8 {
    try f.env.budget.value(v);
    switch (v) {
        .undefined, .null => return "",
        .array => |a| {
            if (a.len == 1 and (a[0] != .object and a[0] != .array and a[0] != .null))
                return jsops.toString(f.env.arena, a[0]);
            const s = (try json.stringify(f.env.arena, v, "")).?;
            try f.env.budget.value(.{ .string = s });
            return s;
        },
        .object => {
            const s = (try json.stringify(f.env.arena, v, "")).?;
            try f.env.budget.value(.{ .string = s });
            return s;
        },
        else => return jsops.toString(f.env.arena, v),
    }
}
