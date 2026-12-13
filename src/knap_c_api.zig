//! C ABI for the knap template engine (include/zmd_template.h).
//!
//! Same memory model as c_api.zig: allocation goes through the host's
//! malloc/free. Results own an arena; free them with `zmd_tpl_result_free`.

const std = @import("std");
const knap = @import("knap/root.zig");

extern fn malloc(size: usize) ?*anyopaque;
extern fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern fn free(ptr: ?*anyopaque) void;

const host_vtable: std.mem.Allocator.VTable = .{
    .alloc = struct {
        fn f(_: *anyopaque, len: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
            return @ptrCast(malloc(len));
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
            return new_len <= mem.len;
        }
    }.f,
    .remap = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
            return @ptrCast(realloc(mem.ptr, new_len));
        }
    }.f,
    .free = struct {
        fn f(_: *anyopaque, mem: []u8, _: std.mem.Alignment, _: usize) void {
            free(mem.ptr);
        }
    }.f,
};
const host: std.mem.Allocator = .{ .ptr = undefined, .vtable = &host_vtable };

pub const ZMD_TPL_OK: c_int = 0;
pub const ZMD_TPL_ENOMEM: c_int = -1;
pub const ZMD_TPL_EINVAL: c_int = -3;
/// The variables text is not valid JSON, or not a JSON object.
pub const ZMD_TPL_EBADJSON: c_int = -4;

/// One error or warning. Strings are not NUL-terminated; use the lengths.
pub const Diagnostic = extern struct {
    message: [*]const u8,
    message_len: usize,
    line: u32,
    column: u32,
    /// Code name such as "PARSE_ERROR" or "FILTER_WARNING" (NUL-terminated, static).
    code: [*:0]const u8,
    /// Filter name for warnings (empty for errors).
    filter: [*]const u8,
    filter_len: usize,
};

pub const Result = extern struct {
    output: [*]const u8,
    output_len: usize,
    errors: [*]const Diagnostic,
    error_count: usize,
    warnings: [*]const Diagnostic,
    warning_count: usize,
    /// Private: the arena that owns everything above.
    arena: *anyopaque,
};

/// Zero means "use the default".
pub const Limits = extern struct {
    max_template_length: u64 = 0,
    max_output_length: u64 = 0,
    max_value_length: u64 = 0,
    max_operations: u64 = 0,
    max_depth: u64 = 0,
};

/// Host callback for names not found in the variables.
/// Return 0 and set (*json, *len) to a malloc'd JSON text for the value;
/// return 1 for "undefined"; return a negative value and set (*json, *len) to a
/// malloc'd UTF-8 message to raise a RESOLVE_ERROR. The library frees *json.
pub const ResolverFn = *const fn (user: ?*anyopaque, name: [*]const u8, name_len: usize, json: *?[*]u8, len: *usize) callconv(.c) c_int;

pub const Engine = struct {
    registry: knap.filter.Registry,
    limits: knap.limits.Overrides = .{},
    allow_regex: bool = true,
    arena: std.heap.ArenaAllocator,
};

const ResolverCtx = struct { func: ResolverFn, user: ?*anyopaque };

fn resolveTrampoline(ctx: ?*anyopaque, arena: std.mem.Allocator, name: []const u8, _: *knap.Object) knap.render.ResolveResult {
    const rc: *const ResolverCtx = @ptrCast(@alignCast(ctx.?));
    var json_ptr: ?[*]u8 = null;
    var json_len: usize = 0;
    const status = rc.func(rc.user, name.ptr, name.len, &json_ptr, &json_len);
    if (status == 1) {
        if (json_ptr) |p| free(p);
        return .{ .ok = .undefined };
    }
    // Copy the host's buffer into the arena (parsed strings slice into it), then release it.
    const copy: ?[]u8 = if (json_ptr) |p| arena.dupe(u8, p[0..json_len]) catch null else &.{};
    if (json_ptr) |p| free(p);
    const owned = copy orelse return .{ .err = "out of memory" };
    if (status != 0) return .{ .err = owned };
    const v = knap.json.parse(arena, owned) catch return .{ .err = "resolver returned invalid JSON" };
    return .{ .ok = v };
}

export fn zmd_tpl_engine_new() ?*Engine {
    const e = host.create(Engine) catch return null;
    e.* = .{ .registry = .empty, .arena = std.heap.ArenaAllocator.init(host) };
    knap.filters.populate(e.arena.allocator(), &e.registry) catch {
        e.arena.deinit();
        host.destroy(e);
        return null;
    };
    return e;
}

export fn zmd_tpl_engine_free(engine: ?*Engine) void {
    const e = engine orelse return;
    e.arena.deinit();
    host.destroy(e);
}

export fn zmd_tpl_engine_set_limits(engine: ?*Engine, limits: ?*const Limits) c_int {
    const e = engine orelse return ZMD_TPL_EINVAL;
    const l = limits orelse return ZMD_TPL_EINVAL;
    const new: @TypeOf(e.limits) = .{
        .max_template_length = if (l.max_template_length != 0) @floatFromInt(l.max_template_length) else null,
        .max_output_length = if (l.max_output_length != 0) @floatFromInt(l.max_output_length) else null,
        .max_value_length = if (l.max_value_length != 0) @floatFromInt(l.max_value_length) else null,
        .max_operations = if (l.max_operations != 0) @floatFromInt(l.max_operations) else null,
        .max_depth = if (l.max_depth != 0) @floatFromInt(l.max_depth) else null,
    };
    // Reject here rather than failing every later render with a parse error.
    if (knap.limits.resolve(new) == .invalid) return ZMD_TPL_EINVAL;
    e.limits = new;
    return ZMD_TPL_OK;
}

/// Non-zero (default) lets `split`/`replace` use regular expressions.
export fn zmd_tpl_engine_set_allow_regex(engine: ?*Engine, allow: c_int) void {
    if (engine) |e| e.allow_regex = allow != 0;
}

// ---------------------------------------------------------------------------
// Custom filters
// ---------------------------------------------------------------------------

pub const ZMD_TPL_FILTER_STRING: c_int = 0;
pub const ZMD_TPL_FILTER_JSON: c_int = 1;
pub const ZMD_TPL_FILTER_ERROR: c_int = -1;

/// The `ZmdTplFilterCall *` handed to callbacks is the engine's filter context.
pub const FilterCall = knap.filter.Ctx;

pub const FilterFn = *const fn (
    user: ?*anyopaque,
    call: *FilterCall,
    value: [*]const u8,
    value_len: usize,
    param: ?[*]const u8,
    param_len: usize,
    out: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;

const HostFilter = struct { func: FilterFn, user: ?*anyopaque };

/// Same rule as the tokenizer's identifiers, so the filter can be named in a template.
fn validFilterName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const start = std.ascii.isAlphabetic(c) or c == '_' or c == '@';
        if (!(start or (i > 0 and (std.ascii.isDigit(c) or c == '-' or c == '.')))) return false;
    }
    return true;
}

fn hostFilterTrampoline(ctx: *knap.filter.Ctx, value: []const u8, param: ?[]const u8) knap.errors.Err!knap.Value {
    const hf: *const HostFilter = @ptrCast(@alignCast(ctx.user.?));
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    const status = hf.func(
        hf.user,
        ctx,
        value.ptr,
        value.len,
        if (param) |p| p.ptr else null,
        if (param) |p| p.len else 0,
        &out_ptr,
        &out_len,
    );
    // Copy the host's buffer into the render arena (parsed JSON slices into it), then release it.
    const text: []const u8 = if (out_ptr) |p| blk: {
        defer free(p);
        break :blk try ctx.arena.dupe(u8, p[0..out_len]);
    } else "";
    switch (status) {
        ZMD_TPL_FILTER_STRING => return .{ .string = text },
        ZMD_TPL_FILTER_JSON => return knap.json.parse(ctx.arena, text) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidJson => ctx.fail("filter returned invalid JSON"),
        },
        else => return ctx.fail(if (text.len > 0) text else "filter reported an error"),
    }
}

/// Register (or replace) a filter implemented by the host.
export fn zmd_tpl_engine_add_filter(engine: ?*Engine, name: ?[*]const u8, name_len: usize, func: ?FilterFn, user: ?*anyopaque) c_int {
    const e = engine orelse return ZMD_TPL_EINVAL;
    const f = func orelse return ZMD_TPL_EINVAL;
    const n = (name orelse return ZMD_TPL_EINVAL)[0..name_len];
    if (!validFilterName(n)) return ZMD_TPL_EINVAL;
    const a = e.arena.allocator();
    const hf = a.create(HostFilter) catch return ZMD_TPL_ENOMEM;
    hf.* = .{ .func = f, .user = user };
    const owned = a.dupe(u8, n) catch return ZMD_TPL_ENOMEM;
    // Replacing keeps the original registry position, like assigning an existing JS object key.
    e.registry.put(a, owned, .{ .func = hostFilterTrampoline, .user = hf }) catch return ZMD_TPL_ENOMEM;
    return ZMD_TPL_OK;
}

/// The filter's input before serialisation, as JSON (NULL when undefined).
export fn zmd_tpl_filter_raw_value(call: ?*FilterCall, len: ?*usize) ?[*]const u8 {
    if (len) |l| l.* = 0;
    const c = call orelse return null;
    const raw = c.raw_value orelse return null;
    const text = (knap.json.stringify(c.arena, raw, "") catch return null) orelse return null;
    if (len) |l| l.* = text.len;
    return text.ptr;
}

/// The evaluated filter arguments, as a JSON array (`[]` when there are none).
export fn zmd_tpl_filter_raw_arguments(call: ?*FilterCall, len: ?*usize) ?[*]const u8 {
    if (len) |l| l.* = 0;
    const c = call orelse return null;
    const args: []const knap.Value = c.raw_arguments orelse &.{};
    const text = (knap.json.stringify(c.arena, .{ .array = args }, "") catch return null) orelse return null;
    if (len) |l| l.* = text.len;
    return text.ptr;
}

/// Report a FILTER_WARNING for the current filter call.
export fn zmd_tpl_filter_warn(call: ?*FilterCall, message: ?[*]const u8, len: usize) c_int {
    const c = call orelse return ZMD_TPL_EINVAL;
    const m = message orelse return ZMD_TPL_EINVAL;
    const copy = c.arena.dupe(u8, m[0..len]) catch return ZMD_TPL_ENOMEM;
    c.warn(copy) catch return ZMD_TPL_ENOMEM;
    return ZMD_TPL_OK;
}

fn diagnostics(a: std.mem.Allocator, errs: []const knap.errors.TemplateError, warns: []const knap.errors.TemplateWarning) !struct { []Diagnostic, []Diagnostic } {
    const e_out = try a.alloc(Diagnostic, errs.len);
    for (errs, e_out) |src, *d| {
        d.* = .{
            .message = src.message.ptr,
            .message_len = src.message.len,
            .line = src.line,
            .column = src.column,
            .code = codeName(src.code),
            .filter = "",
            .filter_len = 0,
        };
    }
    const w_out = try a.alloc(Diagnostic, warns.len);
    for (warns, w_out) |src, *d| {
        d.* = .{
            .message = src.message.ptr,
            .message_len = src.message.len,
            .line = src.line,
            .column = src.column,
            .code = warnName(src.code),
            .filter = src.filter.ptr,
            .filter_len = src.filter.len,
        };
    }
    return .{ e_out, w_out };
}

fn codeName(c: knap.errors.ErrorCode) [*:0]const u8 {
    return switch (c) {
        inline else => |x| @tagName(x),
    };
}

fn warnName(c: knap.errors.WarningCode) [*:0]const u8 {
    return switch (c) {
        inline else => |x| @tagName(x),
    };
}

fn finish(arena_ptr: *std.heap.ArenaAllocator, output: []const u8, errs: []const knap.errors.TemplateError, warns: []const knap.errors.TemplateWarning) ?*Result {
    const a = arena_ptr.allocator();
    const d = diagnostics(a, errs, warns) catch return null;
    const r = a.create(Result) catch return null;
    r.* = .{
        .output = output.ptr,
        .output_len = output.len,
        .errors = d[0].ptr,
        .error_count = d[0].len,
        .warnings = d[1].ptr,
        .warning_count = d[1].len,
        .arena = arena_ptr,
    };
    return r;
}

/// Render `tpl`. `vars_json` must be a JSON object (or empty/NULL for none).
/// `resolver` may be NULL. On success *out receives a result to release with
/// `zmd_tpl_result_free`; template errors are reported inside the result.
export fn zmd_tpl_render(
    engine: ?*const Engine,
    tpl: ?[*]const u8,
    tpl_len: usize,
    vars_json: ?[*]const u8,
    vars_len: usize,
    trim_output: c_int,
    resolver: ?ResolverFn,
    resolver_user: ?*anyopaque,
    out: ?*?*Result,
) c_int {
    const e = engine orelse return ZMD_TPL_EINVAL;
    const out_ptr = out orelse return ZMD_TPL_EINVAL;
    out_ptr.* = null;

    const arena_ptr = host.create(std.heap.ArenaAllocator) catch return ZMD_TPL_ENOMEM;
    arena_ptr.* = std.heap.ArenaAllocator.init(host);
    const a = arena_ptr.allocator();
    // The function returns a status code, not an error union, so `errdefer`
    // would never run: every non-OK return frees the arena here instead.
    const rc = render: {
        // Results point into strings from the inputs, so copy them into the result arena.
        const template: []const u8 = if (tpl) |p| (a.dupe(u8, p[0..tpl_len]) catch break :render ZMD_TPL_ENOMEM) else "";
        var variables: knap.Value = .undefined;
        if (vars_json) |p| if (vars_len > 0) {
            const json = a.dupe(u8, p[0..vars_len]) catch break :render ZMD_TPL_ENOMEM;
            variables = knap.json.parse(a, json) catch |err| switch (err) {
                error.OutOfMemory => break :render ZMD_TPL_ENOMEM,
                error.InvalidJson => break :render ZMD_TPL_EBADJSON,
            };
            if (variables != .object) break :render ZMD_TPL_EBADJSON;
        };

        var rctx: ResolverCtx = undefined;
        var res: ?knap.render.Resolver = null;
        if (resolver) |f| {
            rctx = .{ .func = f, .user = resolver_user };
            res = .{ .ctx = &rctx, .func = resolveTrampoline };
        }

        const eng: knap.engine.Engine = .{ .registry = &e.registry, .limits = e.limits, .allow_regex = e.allow_regex };
        const result = eng.render(a, template, .{ .variables = variables, .resolver = res }, .{ .trim_output = trim_output != 0 }) catch break :render ZMD_TPL_ENOMEM;
        out_ptr.* = finish(arena_ptr, result.output, result.errors, result.warnings) orelse break :render ZMD_TPL_ENOMEM;
        break :render ZMD_TPL_OK;
    };
    if (rc != ZMD_TPL_OK) freeArena(arena_ptr);
    return rc;
}

fn freeArena(arena_ptr: *std.heap.ArenaAllocator) void {
    arena_ptr.deinit();
    host.destroy(arena_ptr);
}

/// Static checks only (syntax, filter names, literal filter arguments).
/// Errors are returned in the result; output is empty.
export fn zmd_tpl_validate(engine: ?*const Engine, tpl: ?[*]const u8, tpl_len: usize, out: ?*?*Result) c_int {
    const e = engine orelse return ZMD_TPL_EINVAL;
    const out_ptr = out orelse return ZMD_TPL_EINVAL;
    out_ptr.* = null;
    const arena_ptr = host.create(std.heap.ArenaAllocator) catch return ZMD_TPL_ENOMEM;
    arena_ptr.* = std.heap.ArenaAllocator.init(host);
    const eng: knap.engine.Engine = .{ .registry = &e.registry, .limits = e.limits, .allow_regex = e.allow_regex };
    const ok = validate: {
        const template: []const u8 = if (tpl) |p| (arena_ptr.allocator().dupe(u8, p[0..tpl_len]) catch break :validate false) else "";
        const errs = eng.validateTemplate(arena_ptr.allocator(), template) catch break :validate false;
        out_ptr.* = finish(arena_ptr, "", errs, &.{}) orelse break :validate false;
        break :validate true;
    };
    if (!ok) {
        freeArena(arena_ptr);
        return ZMD_TPL_ENOMEM;
    }
    return ZMD_TPL_OK;
}

export fn zmd_tpl_result_free(result: ?*Result) void {
    const r = result orelse return;
    const arena_ptr: *std.heap.ArenaAllocator = @ptrCast(@alignCast(r.arena));
    arena_ptr.deinit();
    host.destroy(arena_ptr);
}
