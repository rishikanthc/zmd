//! The `yaml` and `yaml_property` filters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const json = @import("../json.zig");
const js = @import("../js.zig");
const pu = @import("../parser_utils.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter.Ctx;
const Err = errors.Err;
const Validation = filter.ParamValidation;

fn str(s: []const u8) Value {
    return .{ .string = s };
}

pub fn validateYaml(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    const c = try pu.cleanScalarParam(arena, p);
    if (c != null and std.mem.eql(u8, c.?, "flow")) return .{};
    return .{ .valid = false, .err = "accepts only \"flow\"; omit the parameter for block YAML" };
}

fn propertyKey(arena: Allocator, param: ?[]const u8) Allocator.Error!?[]const u8 {
    const p = param orelse return null;
    if (p.len == 0) return null;
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    return if (parts.len == 1) try pu.cleanParamToken(arena, parts[0]) else null;
}

pub fn validateYamlProperty(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    if (try propertyKey(arena, param)) |k| {
        if (js.trim(k).len > 0) return .{};
    }
    return .{ .valid = false, .err = "requires one non-empty property name (e.g., yaml_property:\"director\")" };
}

fn appendHex4(arena: Allocator, out: *std.ArrayList(u8), cu: u16) Allocator.Error!void {
    const digits = "0123456789abcdef";
    try out.appendSlice(arena, "\\u");
    try out.append(arena, digits[(cu >> 12) & 0xf]);
    try out.append(arena, digits[(cu >> 8) & 0xf]);
    try out.append(arena, digits[(cu >> 4) & 0xf]);
    try out.append(arena, digits[cu & 0xf]);
}

/// JSON quoting is YAML-compatible, but YAML treats U+007F-U+009F, U+2028 and
/// U+2029 as line breaks or disallows them in literal form.
fn flow(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    const s = (try json.stringify(arena, v, "")) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == 0x7f) {
            try appendHex4(arena, &out, 0x7f);
            i += 1;
        } else if (c == 0xC2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) {
            try appendHex4(arena, &out, s[i + 1]);
            i += 2;
        } else if (c == 0xE2 and i + 2 < s.len and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            try appendHex4(arena, &out, if (s[i + 2] == 0xA8) 0x2028 else 0x2029);
            i += 3;
        } else {
            try out.append(arena, c);
            i += 1;
        }
    }
    return out.items;
}

fn isReservedWord(k: []const u8) bool {
    const words = [_][]const u8{ "true", "false", "null", "yes", "no", "on", "off", "y", "n" };
    for (words) |w| if (std.ascii.eqlIgnoreCase(w, k)) return true;
    return false;
}

fn isPlainKey(k: []const u8) bool {
    if (k.len == 0) return false;
    if (!(std.ascii.isAlphabetic(k[0]) or k[0] == '_')) return false;
    for (k[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn keyText(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    if (isPlainKey(key) and !isReservedWord(key)) return key;
    return flow(arena, str(key));
}

fn isBlock(v: Value) bool {
    return switch (v) {
        .array => |a| a.len > 0,
        .object => |o| o.len() > 0,
        else => false,
    };
}

fn indentNewlines(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.mem.replaceOwned(u8, arena, s, "\n", "\n  ");
}

fn block(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    switch (v) {
        .array => |items| {
            if (items.len == 0) return "[]";
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, i| {
                if (i > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, "- ");
                try out.appendSlice(arena, try indentNewlines(arena, try block(arena, item)));
            }
            return out.items;
        },
        .object => |o| {
            if (o.len() == 0) return "{}";
            var out: std.ArrayList(u8) = .empty;
            for (o.keys.items, o.vals.items, 0..) |k, item, i| {
                if (i > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, try keyText(arena, k));
                if (isBlock(item)) {
                    try out.appendSlice(arena, ":\n  ");
                    try out.appendSlice(arena, try indentNewlines(arena, try block(arena, item)));
                } else {
                    try out.appendSlice(arena, ": ");
                    try out.appendSlice(arena, try block(arena, item));
                }
            }
            return out.items;
        },
        else => return flow(arena, v),
    }
}

fn containsNonFinite(v: Value) bool {
    switch (v) {
        .number => |n| return !std.math.isFinite(n),
        .array => |a| {
            for (a) |x| if (containsNonFinite(x)) return true;
            return false;
        },
        .object => |o| {
            for (o.vals.items) |x| if (containsNonFinite(x)) return true;
            return false;
        },
        else => return false,
    }
}

fn collection(ctx: *Ctx, value: []const u8) Err!?Value {
    const arena = ctx.arena;
    var text = value;
    if (ctx.raw_value) |rv| {
        if ((rv == .array or rv == .object) and containsNonFinite(rv)) {
            try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not serialize a collection containing a number outside the finite JavaScript range");
            return null;
        }
        // The renderer's string argument unwraps singleton primitive arrays.
        if (rv == .array) text = (try json.stringify(arena, rv, "")) orelse "";
    }
    const parsed = json.parse(arena, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
    if (parsed == .array or parsed == .object) {
        if (containsNonFinite(parsed)) {
            try ctx.warnCode(.INVALID_FILTER_INPUT, "Could not serialize a JSON collection containing a number outside the finite JavaScript range");
            return null;
        }
        return parsed;
    }
    return null;
}

fn scalar(ctx: *Ctx, value: []const u8) Allocator.Error![]const u8 {
    if (ctx.raw_value) |rv| {
        switch (rv) {
            .null, .bool => return flow(ctx.arena, rv),
            .number => |n| if (std.math.isFinite(n)) return flow(ctx.arena, rv),
            else => {},
        }
    }
    return flow(ctx.arena, str(value));
}

pub fn yaml(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (try collection(ctx, value)) |parsed| {
        const opt = try pu.cleanScalarParam(arena, param);
        if (opt != null and std.mem.eql(u8, opt.?, "flow")) return str(try flow(arena, parsed));
        return str(try block(arena, parsed));
    }
    return str(try scalar(ctx, value));
}

pub fn yaml_property(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const key = (try propertyKey(arena, param)) orelse return str(value);
    if (js.trim(key).len == 0) return str(value);
    if (try collection(ctx, value)) |parsed| {
        const o = try Object.create(arena);
        try o.set(arena, key, parsed);
        return str(try block(arena, .{ .object = o }));
    }
    return str(try std.fmt.allocPrint(arena, "{s}: {s}", .{ try keyText(arena, key), try scalar(ctx, value) }));
}
