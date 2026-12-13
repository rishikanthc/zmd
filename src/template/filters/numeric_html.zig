//! Filter group: numeric_html — calc, round, number_format, date, date_modify,
//! duration, strip_tags, remove_tags, replace_tags, remove_attr, strip_attr.

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const js = @import("../js.zig");
const json = @import("../json.zig");
const jsops = @import("../jsops.zig");
const parser_utils = @import("../parser_utils.zig");
const filter_util = @import("../filter_util.zig");
const datetime = @import("../datetime.zig");
const value_mod = @import("../value.zig");
const tags = @import("numeric_html_tags.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter.Ctx;

pub const Entry = struct { name: []const u8, filter: filter.Filter };

pub const entries = [_]Entry{
    .{ .name = "calc", .filter = .{ .func = calc, .validate = validateCalcParams, .example = "calc:\"+10\"" } },
    .{ .name = "date", .filter = .{ .func = date, .example = "date:\"YYYY-MM-DD\"" } },
    .{ .name = "date_modify", .filter = .{ .func = date_modify, .validate = validateDateModifyParams, .example = "date_modify:\"+1 day\"" } },
    .{ .name = "duration", .filter = .{ .func = duration } },
    .{ .name = "number_format", .filter = .{ .func = number_format } },
    .{ .name = "remove_attr", .filter = .{ .func = tags.remove_attr } },
    .{ .name = "remove_tags", .filter = .{ .func = tags.remove_tags } },
    .{ .name = "replace_tags", .filter = .{ .func = tags.replace_tags } },
    .{ .name = "round", .filter = .{ .func = round, .validate = validateRoundParams, .example = "round:2" } },
    .{ .name = "strip_attr", .filter = .{ .func = tags.strip_attr } },
    .{ .name = "strip_tags", .filter = .{ .func = tags.strip_tags } },
};

/// Return a reason when a differential-test mismatch is a documented divergence
/// (see docs/template-divergences.md); null otherwise.
pub fn knownDivergence(template: []const u8, variables_json: []const u8, filters: []const []const u8) ?[]const u8 {
    _ = variables_json;
    var uses_date = false;
    for (filters) |f| {
        if (std.mem.eql(u8, f, "date")) uses_date = true;
    }
    if (uses_date and usesUnsupportedDateToken(template))
        return "date format tokens z, zzz and gggg need dayjs plugins the reference does not load; the reference fails with an engine-specific TypeError message, the port reports a fixed message";
    return null;
}

/// Does a `date:` argument in the template mention the z / zzz / gggg tokens?
fn usesUnsupportedDateToken(template: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, template, from, "date:")) |at| {
        const end = std.mem.indexOfPos(u8, template, at, "}}") orelse template.len;
        const arg = template[at..end];
        if (std.mem.indexOf(u8, arg, "gggg") != null or std.mem.indexOfScalar(u8, arg[5..], 'z') != null) return true;
        from = at + 5;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Shared numeric helpers
// ---------------------------------------------------------------------------

fn valid() filter.ParamValidation {
    return .{ .valid = true };
}

fn invalid(msg: []const u8) filter.ParamValidation {
    return .{ .valid = false, .err = msg };
}

/// `Number.prototype.toFixed` on a finite or non-finite number (exact, round half up).
pub fn toFixed(arena: Allocator, x: f64, digits: usize) Allocator.Error![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (!std.math.isFinite(x) or @abs(x) >= 1e21) return js.numberToString(arena, x);
    const Big = u1536;
    const neg = x < 0;
    const bits: u64 = @bitCast(@abs(x));
    const exp: i32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    const m: u64 = if (exp == 0) frac else frac | (@as(u64, 1) << 52);
    const e: i32 = if (exp == 0) -1074 else exp - 1075;
    var pow10: Big = 1;
    var k: usize = 0;
    while (k < digits) : (k += 1) pow10 *= 10;
    var n: Big = undefined;
    if (e >= 0) {
        n = (@as(Big, m) << @intCast(e)) * pow10;
    } else {
        const s: i32 = -e;
        const num: Big = @as(Big, m) * pow10;
        n = (num + (@as(Big, 1) << @intCast(s - 1))) >> @intCast(s);
    }
    var rev: std.ArrayList(u8) = .empty;
    while (n != 0) {
        try rev.append(arena, @intCast('0' + @as(u8, @intCast(n % 10))));
        n /= 10;
    }
    while (rev.items.len < digits + 1) try rev.append(arena, '0');
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(arena, '-');
    var i: usize = rev.items.len;
    while (i > 0) {
        i -= 1;
        try out.append(arena, rev.items[i]);
        if (digits > 0 and i == digits) try out.append(arena, '.');
    }
    return out.items;
}

/// JavaScript `Math.round`.
fn jsRound(x: f64) f64 {
    if (!std.math.isFinite(x)) return x;
    const fl = @floor(x);
    var r = if (x - fl >= 0.5) fl + 1 else fl;
    if (r == 0 and (x < 0 or std.math.signbit(x))) r = -0.0;
    return r;
}

/// JavaScript `parseFloat`; NaN when there is no numeric prefix.
fn jsParseFloat(s_in: []const u8) f64 {
    const s = js.trimStart(s_in);
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    if (std.mem.startsWith(u8, s[i..], "Infinity")) return if (s[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
    const ms = i;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        const save = i;
        i += 1;
        var frac: usize = 0;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) frac += 1;
        digits += frac;
        if (frac == 0 and digits == 0) i = save;
    }
    if (digits == 0) return std.math.nan(f64);
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const ds = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > ds) i = j;
    }
    _ = ms;
    return std.fmt.parseFloat(f64, s[0..i]) catch std.math.nan(f64);
}

fn warnInvalidInput(ctx: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    try ctx.warnCode(.INVALID_FILTER_INPUT, try std.fmt.allocPrint(ctx.arena, fmt, args));
}

// ---------------------------------------------------------------------------
// calc
// ---------------------------------------------------------------------------

fn splitOperator(operation: []const u8) struct { op: []const u8, rest: []const u8 } {
    if (std.mem.startsWith(u8, operation, "**")) return .{ .op = "**", .rest = operation[2..] };
    if (operation.len == 0) return .{ .op = "", .rest = "" };
    const l = js.decodeAt(operation, 0).len;
    return .{ .op = operation[0..l], .rest = operation[l..] };
}

pub fn validateCalcParams(arena: Allocator, param: ?[]const u8) Allocator.Error!filter.ParamValidation {
    const p = param orelse return invalid("requires an operation (e.g., calc:\"+10\", calc:\"*2\")");
    if (p.len == 0) return invalid("requires an operation (e.g., calc:\"+10\", calc:\"*2\")");
    const operation = js.trim((try parser_utils.cleanScalarParam(arena, p)) orelse "");
    if (operation.len == 0) return invalid("operation cannot be empty");
    const sp = splitOperator(operation);
    const ops = [_][]const u8{ "+", "-", "*", "/", "^", "**" };
    var ok = false;
    for (ops) |o| if (std.mem.eql(u8, o, sp.op)) {
        ok = true;
    };
    if (!ok) return invalid(try std.fmt.allocPrint(arena, "invalid operator \"{s}\". Use +, -, *, /, ^ or **", .{sp.op}));
    if (sp.rest.len == 0 or std.math.isNan(js.stringToNumber(sp.rest)))
        return invalid("requires a number after the operator (e.g., \"+10\")");
    return valid();
}

pub fn calc(ctx: *Ctx, str: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const has_raw = ctx.raw_value != null;
    const original: Value = if (ctx.raw_value) |rv| rv else .{ .string = str };
    const p = param orelse return original;
    if (has_raw and original.isNullish()) return original;

    const num = filter_util.finiteNumber(.{ .string = str }) orelse {
        try warnInvalidInput(ctx, "Could not parse \"{s}\" as a number", .{str});
        return original;
    };
    const operation = js.trim((try parser_utils.cleanScalarParam(arena, p)) orelse "");
    const sp = splitOperator(operation);
    const value = js.stringToNumber(sp.rest);
    if (std.math.isNan(value)) return original;
    var result: f64 = undefined;
    if (std.mem.eql(u8, sp.op, "+")) {
        result = num + value;
    } else if (std.mem.eql(u8, sp.op, "-")) {
        result = num - value;
    } else if (std.mem.eql(u8, sp.op, "*")) {
        result = num * value;
    } else if (std.mem.eql(u8, sp.op, "/")) {
        result = num / value;
    } else if (std.mem.eql(u8, sp.op, "**") or std.mem.eql(u8, sp.op, "^")) {
        result = jsPow(num, value);
    } else return original;
    if (!std.math.isFinite(result)) {
        try warnInvalidInput(ctx, "Calculation produced a non-finite result for \"{s}\"", .{str});
        return original;
    }
    return .{ .number = js.stringToNumber(try toFixed(arena, result, 10)) };
}

/// `Math.pow` with the ECMAScript special cases that differ from C `pow`.
fn jsPow(x: f64, y: f64) f64 {
    if (std.math.isNan(y)) return std.math.nan(f64);
    if (y == 0) return 1;
    if ((x == 1 or x == -1) and std.math.isInf(y)) return std.math.nan(f64);
    return c_pow(x, y);
}

extern "c" fn pow(x: f64, y: f64) f64;
const c_pow = pow;

// ---------------------------------------------------------------------------
// round
// ---------------------------------------------------------------------------

pub fn validateRoundParams(arena: Allocator, param: ?[]const u8) Allocator.Error!filter.ParamValidation {
    const p = param orelse return valid();
    if (p.len == 0) return valid();
    const n = jsops.parseInt10((try parser_utils.cleanScalarParam(arena, p)) orelse "") orelse
        return invalid("decimal places must be a number (e.g., round:2)");
    if (n < 0) return invalid("decimal places must be non-negative (e.g., round:2)");
    return valid();
}

/// `Math.round(num * 10^d) / 10^d`; null when not finite.
fn roundNumber(num: f64, decimals: ?f64) ?f64 {
    if (decimals) |d| {
        const factor = jsPow(10, d);
        const r = jsRound(num * factor) / factor;
        return if (std.math.isFinite(r)) r else null;
    }
    const r = jsRound(num);
    return if (std.math.isFinite(r)) r else null;
}

const RoundState = struct {
    ctx: *Ctx,
    decimals: ?f64,
    non_finite: bool = false,

    fn process(self: *RoundState, v: Value) Allocator.Error!Value {
        switch (v) {
            .number => |n| {
                if (!std.math.isFinite(n)) {
                    self.non_finite = true;
                    return v;
                }
                if (roundNumber(n, self.decimals)) |r| return .{ .number = r };
                self.non_finite = true;
                return v;
            },
            .string => {
                const n = filter_util.finiteNumber(v) orelse return v;
                if (roundNumber(n, self.decimals)) |r| return .{ .number = r };
                self.non_finite = true;
                return v;
            },
            .array => |items| {
                const out = try self.ctx.arena.alloc(Value, items.len);
                for (items, 0..) |it, i| out[i] = try self.process(it);
                return .{ .array = out };
            },
            .object => |o| {
                const n = try Object.create(self.ctx.arena);
                for (o.keys.items, o.vals.items) |k, val| try n.set(self.ctx.arena, k, try self.process(val));
                return .{ .object = n };
            },
            else => return v,
        }
    }
};

pub fn round(ctx: *Ctx, input: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const clean = try parser_utils.cleanScalarParam(arena, param);
    var decimals: ?f64 = null;
    if (clean) |c| {
        if (c.len > 0) decimals = jsops.parseInt10(c) orelse std.math.nan(f64);
        if (std.math.isNan(js.stringToNumber(c))) return filter_util.collectionInputValue(ctx, input, true);
    }
    const value = try filter_util.collectionInputValue(ctx, input, true);
    if (value.isNullish()) return value;
    if (value != .array and value != .object) {
        const n = filter_util.finiteNumber(value) orelse {
            try warnInvalidInput(ctx, "Could not parse \"{s}\" as a number", .{input});
            return value;
        };
        return .{ .number = roundNumber(n, decimals) orelse {
            try warnInvalidInput(ctx, "Rounding produced a non-finite result for \"{s}\"", .{input});
            return value;
        } };
    }
    var st: RoundState = .{ .ctx = ctx, .decimals = decimals };
    const result = try st.process(value);
    if (st.non_finite) try warnInvalidInput(ctx, "Could not round one or more non-finite collection values", .{});
    return result;
}

// ---------------------------------------------------------------------------
// number_format
// ---------------------------------------------------------------------------

const NfError = error{ OutOfMemory, ToFixedRange };

fn unescapeBackslash(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const d = js.decodeAt(s, i + 1);
            if (d.cp != '\n' and d.cp != '\r' and d.cp != 0x2028 and d.cp != 0x2029) {
                try out.appendSlice(arena, s[i + 1 .. i + 1 + d.len]);
                i += 1 + d.len;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

const NfOpts = struct { decimals: f64, dec_point: []const u8, sep: []const u8 };

fn formatNumber(arena: Allocator, num: f64, o: NfOpts) NfError![]const u8 {
    if (o.decimals < 0 or o.decimals > 100) return error.ToFixedRange;
    const fixed = try toFixed(arena, num, @intFromFloat(o.decimals));
    // parts = fixed.split('.'); parts[0] gets the thousands separators; join(decPoint)
    const dot = std.mem.indexOfScalar(u8, fixed, '.');
    const int_part = if (dot) |d| fixed[0..d] else fixed;
    var out: std.ArrayList(u8) = .empty;
    var digits_start: usize = 0;
    if (int_part.len > 0 and int_part[0] == '-') digits_start = 1;
    var all_digits = int_part.len > digits_start;
    for (int_part[digits_start..]) |c| if (!std.ascii.isDigit(c)) {
        all_digits = false;
    };
    if (all_digits) {
        try out.appendSlice(arena, int_part[0..digits_start]);
        const nd = int_part.len - digits_start;
        for (int_part[digits_start..], 0..) |c, i| {
            if (i > 0 and (nd - i) % 3 == 0) try out.appendSlice(arena, o.sep);
            try out.append(arena, c);
        }
    } else try out.appendSlice(arena, int_part);
    if (dot) |d| {
        // every '.' of the tail is a separator between parts
        var rest = fixed[d..];
        while (std.mem.indexOfScalar(u8, rest, '.')) |at| {
            try out.appendSlice(arena, rest[0..at]);
            try out.appendSlice(arena, o.dec_point);
            rest = rest[at + 1 ..];
        }
        try out.appendSlice(arena, rest);
    }
    return out.items;
}

fn nfProcess(arena: Allocator, v: Value, o: NfOpts) NfError!Value {
    switch (v) {
        .number => |n| return .{ .string = try formatNumber(arena, n, o) },
        .string => |s| {
            const n = jsParseFloat(s);
            if (std.math.isNan(n)) return v;
            return .{ .string = try formatNumber(arena, n, o) };
        },
        .array => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |it, i| out[i] = try nfProcess(arena, it, o);
            return .{ .array = out };
        },
        .object => |ob| {
            const n = try Object.create(arena);
            for (ob.keys.items, ob.vals.items) |k, val| try n.set(arena, k, try nfProcess(arena, val, o));
            return .{ .object = n };
        },
        else => return v,
    }
}

pub fn number_format(ctx: *Ctx, input: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    var decimals: f64 = 0;
    var dec_point: []const u8 = ".";
    var sep: []const u8 = ",";
    if (param) |p| {
        const raw = try parser_utils.splitParams(arena, parser_utils.unwrapParamList(p));
        if (raw.len >= 1) decimals = jsops.parseInt10(parser_utils.unquoteParamToken(raw[0])) orelse 0;
        if (raw.len >= 2) dec_point = try unescapeBackslash(arena, parser_utils.unquoteParamToken(raw[1]));
        if (raw.len >= 3) sep = try unescapeBackslash(arena, parser_utils.unquoteParamToken(raw[2]));
    }
    const parsed: Value = json.parse(arena, input) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => .{ .string = input },
    };
    const result = nfProcess(arena, parsed, .{ .decimals = decimals, .dec_point = dec_point, .sep = sep }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ToFixedRange => {
            try ctx.warn("Could not format number: toFixed() digits argument must be between 0 and 100");
            return .{ .string = input };
        },
    };
    if (result == .string) return result;
    return .{ .string = try filter_util.toJson(arena, result) };
}

// ---------------------------------------------------------------------------
// date, date_modify
// ---------------------------------------------------------------------------

pub fn date(ctx: *Ctx, str: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    if (str.len == 0) return .{ .string = str };
    const is_now = std.mem.eql(u8, str, "now");
    const p = param orelse {
        const t: ?i64 = if (is_now) datetime.nowMs() else try datetime.parseAuto(arena, str);
        return .{ .string = try formatOrFail(ctx, t, "YYYY-MM-DD") };
    };
    const params = try parser_utils.splitParams(arena, parser_utils.unwrapParamList(p));
    const out_format = parser_utils.unquoteParamToken(params[0]);
    const in_format: []const u8 = if (params.len > 1) parser_utils.unquoteParamToken(params[1]) else "";
    var t: ?i64 = undefined;
    if (in_format.len > 0) {
        // dayjs cannot parse a Date object against a format string: `now` is invalid here.
        t = if (is_now) null else try datetime.parseWithFormat(arena, str, in_format, datetime.nowMs());
    } else {
        t = if (is_now) datetime.nowMs() else try datetime.parseAuto(arena, str);
    }
    if (t == null) {
        try warnInvalidInput(ctx, "Could not parse \"{s}\" as a date", .{str});
        return .{ .string = str };
    }
    return .{ .string = try formatOrFail(ctx, t, out_format) };
}

fn formatOrFail(ctx: *Ctx, t: ?i64, fmt: []const u8) errors.Err![]const u8 {
    return datetime.format(ctx.arena, t, fmt) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedToken => ctx.fail("unsupported date format token (z, zzz and gggg are not available)"),
    };
}

const Modifier = struct { op: u8, amount: []const u8, unit: []const u8 };

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn skipSpaces(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (!js.isJsSpace(d.cp)) break;
        i += d.len;
    }
    return i;
}

/// `/^([+-])\s*(\d+)\s*(\w+)s?$/` with its backtracking on the digit run.
fn parseModifier(s: []const u8) ?Modifier {
    if (s.len == 0 or (s[0] != '+' and s[0] != '-')) return null;
    const d0 = skipSpaces(s, 1);
    var d1 = d0;
    while (d1 < s.len and std.ascii.isDigit(s[d1])) d1 += 1;
    if (d1 == d0) return null;
    const un0 = skipSpaces(s, d1);
    if (un0 < s.len) {
        for (s[un0..]) |c| if (!isWordChar(c)) return null;
        return .{ .op = s[0], .amount = s[d0..d1], .unit = s[un0..] };
    }
    // Nothing after the digits (and no whitespace): the last digit becomes the unit.
    if (un0 == d1 and d1 - d0 >= 2) return .{ .op = s[0], .amount = s[d0 .. d1 - 1], .unit = s[d1 - 1 .. d1] };
    return null;
}

pub fn validateDateModifyParams(arena: Allocator, param: ?[]const u8) Allocator.Error!filter.ParamValidation {
    const p = param orelse return invalid("requires a modifier (e.g., date_modify:\"+1 day\", \"-2 weeks\")");
    if (p.len == 0) return invalid("requires a modifier (e.g., date_modify:\"+1 day\", \"-2 weeks\")");
    const clean = js.trim((try parser_utils.cleanScalarParam(arena, p)) orelse "");
    const m = parseModifier(clean) orelse return invalid("invalid format. Use \"+1 day\", \"-2 weeks\", etc.");
    var lower = try jsops.lowerAscii(arena, m.unit);
    if (lower.len > 0 and lower[lower.len - 1] == 's') lower = lower[0 .. lower.len - 1];
    const units = [_][]const u8{ "year", "month", "week", "day", "hour", "minute", "second" };
    for (units) |u| if (std.mem.eql(u8, u, lower)) return valid();
    return invalid(try std.fmt.allocPrint(arena, "invalid unit \"{s}\". Use year, month, week, day, hour, minute, or second", .{m.unit}));
}

pub fn date_modify(ctx: *Ctx, str: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const p = param orelse return .{ .string = str };
    if (str.len == 0) return .{ .string = str };
    const t = (try datetime.parseAuto(arena, str)) orelse {
        try warnInvalidInput(ctx, "Could not parse \"{s}\" as a date", .{str});
        return .{ .string = str };
    };
    const clean = js.trim((try parser_utils.cleanScalarParam(arena, p)) orelse "");
    const m = parseModifier(clean) orelse return .{ .string = str };
    const amount = std.fmt.parseFloat(f64, m.amount) catch std.math.inf(f64);
    const unit = datetime.unitFromName(m.unit);
    const result = datetime.add(t, if (m.op == '+') amount else -amount, unit);
    return .{ .string = try formatOrFail(ctx, result, "YYYY-MM-DD") };
}

// ---------------------------------------------------------------------------
// duration
// ---------------------------------------------------------------------------

fn isLineTerminator(cp: u21) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

fn hasLineTerminator(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (isLineTerminator(d.cp)) return true;
        i += d.len;
    }
    return false;
}

/// `/^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$/` → total seconds.
fn parseIsoDuration(s: []const u8) ?f64 {
    if (s.len == 0 or s[0] != 'P') return null;
    var i: usize = 1;
    var total: f64 = 0;
    const date_parts = [_]struct { u8, f64 }{ .{ 'Y', 365 * 24 * 3600 }, .{ 'M', 30 * 24 * 3600 }, .{ 'D', 24 * 3600 } };
    for (date_parts) |dp| {
        if (optNumber(s, i, dp[0])) |r| {
            total += r.value * dp[1];
            i = r.next;
        }
    }
    if (i < s.len and s[i] == 'T') {
        i += 1;
        const time_parts = [_]struct { u8, f64 }{ .{ 'H', 3600 }, .{ 'M', 60 }, .{ 'S', 1 } };
        for (time_parts) |tp| {
            if (optNumber(s, i, tp[0])) |r| {
                total += r.value * tp[1];
                i = r.next;
            }
        }
    }
    if (i != s.len) return null;
    return total;
}

fn optNumber(s: []const u8, i: usize, designator: u8) ?struct { value: f64, next: usize } {
    var j = i;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    if (j == i or j >= s.len or s[j] != designator) return null;
    const v = std.fmt.parseFloat(f64, s[i..j]) catch std.math.inf(f64);
    return .{ .value = v, .next = j + 1 };
}

fn padZero(arena: Allocator, n: f64) Allocator.Error![]const u8 {
    const s = try js.numberToString(arena, n);
    if (js.utf16Len(s) >= 2) return s;
    return std.fmt.allocPrint(arena, "0{s}", .{s});
}

fn formatDuration(arena: Allocator, total_seconds: f64, fmt_param: ?[]const u8) Allocator.Error![]const u8 {
    const ms = total_seconds * 1000;
    var fmt: []const u8 = undefined;
    if (fmt_param) |f| {
        if (f.len > 0) fmt = f else fmt = if (ms / 3_600_000 >= 1) "HH:mm:ss" else "mm:ss";
    } else fmt = if (ms / 3_600_000 >= 1) "HH:mm:ss" else "mm:ss";
    // format.replace(/^["'(](.*)["')]$/g, '$1')
    if (fmt.len >= 2 and (fmt[0] == '"' or fmt[0] == '\'' or fmt[0] == '(') and
        (fmt[fmt.len - 1] == '"' or fmt[fmt.len - 1] == '\'' or fmt[fmt.len - 1] == ')') and
        !hasLineTerminator(fmt[1 .. fmt.len - 1]))
    {
        fmt = fmt[1 .. fmt.len - 1];
    }
    const hours = @floor(ms / 3_600_000);
    const rem_h = @rem(ms, 3_600_000);
    const minutes = @trunc(rem_h / 60_000);
    const seconds = @trunc(@rem(rem_h, 60_000) / 1000);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < fmt.len) {
        const rest = fmt[i..];
        if (std.mem.startsWith(u8, rest, "HH")) {
            try out.appendSlice(arena, try padZero(arena, hours));
            i += 2;
        } else if (rest[0] == 'H') {
            try out.appendSlice(arena, try js.numberToString(arena, hours));
            i += 1;
        } else if (std.mem.startsWith(u8, rest, "mm")) {
            try out.appendSlice(arena, try padZero(arena, minutes));
            i += 2;
        } else if (rest[0] == 'm') {
            try out.appendSlice(arena, try js.numberToString(arena, minutes));
            i += 1;
        } else if (std.mem.startsWith(u8, rest, "ss")) {
            try out.appendSlice(arena, try padZero(arena, seconds));
            i += 2;
        } else if (rest[0] == 's') {
            try out.appendSlice(arena, try js.numberToString(arena, seconds));
            i += 1;
        } else {
            try out.append(arena, rest[0]);
            i += 1;
        }
    }
    return out.items;
}

pub fn duration(ctx: *Ctx, str_in: []const u8, param: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    if (str_in.len == 0) return .{ .string = str_in };
    var str = str_in;
    // str.replace(/^["'](.*)["']$/g, '$1')
    if (str.len >= 2 and (str[0] == '"' or str[0] == '\'') and (str[str.len - 1] == '"' or str[str.len - 1] == '\'') and
        !hasLineTerminator(str[1 .. str.len - 1]))
    {
        str = str[1 .. str.len - 1];
    }
    if (parseIsoDuration(str)) |total| return .{ .string = try formatDuration(arena, total, param) };
    if (jsops.parseInt10(str)) |seconds| return .{ .string = try formatDuration(arena, seconds, param) };
    return .{ .string = str };
}

// ---------------------------------------------------------------------------
// Tests (ported from the reference's tests/filters/*.test.ts)
// ---------------------------------------------------------------------------

const testing = std.testing;
const Harness = @import("../filter_testing.zig").Harness;

fn expectValid(f: filter.ParamValidator, h: *Harness, p: ?[]const u8) !void {
    const r = try f(h.arena(), p);
    try testing.expect(r.valid);
}

fn expectInvalid(f: filter.ParamValidator, h: *Harness, p: ?[]const u8, contains: []const u8) !void {
    const r = try f(h.arena(), p);
    try testing.expect(!r.valid);
    try testing.expect(std.mem.indexOf(u8, r.err.?, contains) != null);
}

test "calc filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(calc, "5", "+10", null, "15");
    try h.expectJson(calc, "10", "-3", null, "7");
    try h.expectJson(calc, "5", "*3", null, "15");
    try h.expectJson(calc, "10", "/2", null, "5");
    try h.expectJson(calc, "2", "**3", null, "8");
    try h.expectJson(calc, "2", "^3", null, "8");
    try h.expectJson(calc, "hello", "+10", null, "\"hello\"");
    try h.expectJson(calc, "5.5", "+2.5", null, "8");
    try h.expectJson(calc, "-5", "+10", null, "5");
    try h.expectJson(calc, "5", "\" +1 \"", null, "6");
    try h.expectJson(calc, "5", null, null, "\"5\"");
    try h.expectJson(calc, "0x1A", "+1", null, "27");
    try h.expectJson(calc, "0.1", "+0.2", null, "0.3");
    // strict parsing warns and preserves the input
    for ([_][]const u8{ "", "  ", "42abc", "abc" }) |v| {
        h.warnings.clearRetainingCapacity();
        const r = try h.call(calc, v, "+10", .{ .string = v });
        try testing.expectEqualStrings(v, r.string);
        try testing.expectEqual(@as(usize, 1), h.warnings.items.len);
        try testing.expect(h.warnings.items[0].code == .INVALID_FILTER_INPUT);
    }
    // missing / null pass through without warnings
    h.warnings.clearRetainingCapacity();
    const r = try h.call(calc, "", "+10", .null);
    try testing.expect(r == .null);
    const r2 = try h.call(calc, "", "+10", .undefined);
    try testing.expect(r2 == .undefined);
    try testing.expectEqual(@as(usize, 0), h.warnings.items.len);
    // non-finite result warns and keeps the typed value
    const r3 = try h.call(calc, "42.567", "/0", .{ .number = 42.567 });
    try testing.expectEqual(@as(f64, 42.567), r3.number);
    try testing.expectEqual(@as(usize, 1), h.warnings.items.len);
    // singleton primitive array unwrapped by the engine: string input "42"
    try h.expectJson(calc, "42", "+1", null, "43");
}

test "calc param validation" {
    var h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "+10", "-5", "*2", "/3", "**2", "^3", "\"+10\"", "\" +1 \"" }) |p| try expectValid(validateCalcParams, h, p);
    try expectInvalid(validateCalcParams, h, null, "requires");
    try expectInvalid(validateCalcParams, h, "%5", "invalid operator");
    try expectInvalid(validateCalcParams, h, "+", "number");
    try expectInvalid(validateCalcParams, h, "+abc", "number");
}

test "round filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(round, "3.7", null, null, "4");
    try h.expectJson(round, "3.2", null, null, "3");
    try h.expectJson(round, "3.14159", "2", null, "3.14");
    try h.expectJson(round, "3.5", null, null, "4");
    try h.expectJson(round, "-3.7", null, null, "-4");
    try h.expectJson(round, "5", null, null, "5");
    try h.expectJson(round, "hello", null, null, "\"hello\"");
    try h.expectJson(round, "3.14159", "0", null, "3");
    try h.expectJson(round, " 42.5 ", "1", null, "42.5");
    try h.expectJson(round, "0x1A", null, null, "26");
    for ([_][]const u8{ "", "  ", "42abc", "abc" }) |v| {
        h.warnings.clearRetainingCapacity();
        const r = try h.call(round, v, "1", .{ .string = v });
        try testing.expectEqualStrings(v, r.string);
        try testing.expectEqual(@as(usize, 1), h.warnings.items.len);
        try testing.expect(h.warnings.items[0].code == .INVALID_FILTER_INPUT);
    }
    h.warnings.clearRetainingCapacity();
    try testing.expect((try h.call(round, "", null, .null)) == .null);
    try testing.expect((try h.call(round, "", null, .undefined)) == .undefined);
    try testing.expectEqual(@as(usize, 0), h.warnings.items.len);
    try h.expectJson(round, "{\"price\":\"42.567\",\"title\":\"Neo\",\"loose\":\"42abc\"}", "2", null, "{\"price\":42.57,\"title\":\"Neo\",\"loose\":\"42abc\"}");
    try h.expectJson(round, "  [1.23,\"2.34\"]", "1", null, "[1.2,2.3]");
    try h.expectJson(round, "1.2345678901234", "12", null, "1.234567890123");

    // overflow keeps the scalar and warns
    h.warnings.clearRetainingCapacity();
    const big = try h.call(round, "1e+308", "10", .{ .number = 1e308 });
    try testing.expectEqual(@as(f64, 1e308), big.number);
    try testing.expectEqual(@as(usize, 1), h.warnings.items.len);
    try testing.expect(h.warnings.items[0].code == .INVALID_FILTER_INPUT);

    // collection with an overflowing member: one aggregate warning
    h.warnings.clearRetainingCapacity();
    const values = try h.parseJson("[1.234567890123,\"42abc\",1e308]");
    const rr = try h.call(round, "[1.234567890123,\"42abc\",1e+308]", "10", values);
    try testing.expectEqualStrings("[1.2345678901,\"42abc\",1e+308]", try h.toJson(rr));
    try testing.expectEqual(@as(usize, 1), h.warnings.items.len);

    // existing non-finite member
    h.warnings.clearRetainingCapacity();
    const nf = try h.arena().dupe(Value, &.{ .{ .number = 1.234 }, .{ .number = std.math.inf(f64) } });
    const rr2 = try h.call(round, "", "2", .{ .array = nf });
    try testing.expectEqual(@as(f64, 1.23), rr2.array[0].number);
    try testing.expect(std.math.isInf(rr2.array[1].number));
    try testing.expectEqual(@as(usize, 1), h.warnings.items.len);

    // singleton collection shape preserved
    const single = try h.parseJson("[42.5]");
    const rr3 = try h.call(round, "42.5", null, single);
    try testing.expectEqualStrings("[43]", try h.toJson(rr3));

    // non-numeric collection members: no warning
    h.warnings.clearRetainingCapacity();
    const obj = try h.parseJson("{\"name\":\"Neo\",\"note\":\"42abc\"}");
    const rr4 = try h.call(round, "{\"name\":\"Neo\",\"note\":\"42abc\"}", "1", obj);
    try testing.expectEqualStrings("{\"name\":\"Neo\",\"note\":\"42abc\"}", try h.toJson(rr4));
    try testing.expectEqual(@as(usize, 0), h.warnings.items.len);
}

test "round param validation" {
    var h = try Harness.create();
    defer h.destroy();
    try expectValid(validateRoundParams, h, null);
    for ([_][]const u8{ "0", "2", "10" }) |p| try expectValid(validateRoundParams, h, p);
    try expectInvalid(validateRoundParams, h, "abc", "must be a number");
    try expectInvalid(validateRoundParams, h, "-2", "non-negative");
}

test "number_format filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(number_format, "1000", null, "1,000");
    try h.expectString(number_format, "1234567", null, "1,234,567");
    try h.expectString(number_format, "1234567.89", "2", "1,234,567.89");
    try h.expectString(number_format, "123", null, "123");
    try h.expectString(number_format, "0", null, "0");
    try h.expectString(number_format, "hello", null, "hello");
    try h.expectString(number_format, "-1234567", null, "-1,234,567");
    try h.expectString(number_format, "1234", "(0,\".\",\"\\\\x\")", "1\\x234");
    // JS toFixed rounds ties away from zero on the exact value
    try h.expectString(number_format, "2.5", "0", "3");
    try h.expectString(number_format, "1.005", "2", "1.00");
    try h.expectString(number_format, "[1000,\"2500.5\",true]", null, "[\"1,000\",\"2,501\",true]");
}

test "date filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(date, "2024-12-01", "YYYY-MM-DD", "2024-12-01");
    try h.expectString(date, "12/01/2024", "(\"YYYY-MM-DD\", \"MM/DD/YYYY\")", "2024-12-01");
    try h.expectString(date, "2024-12-01", "DD/MM/YYYY", "01/12/2024");
    try h.expectString(date, "2024-12-01", "YYYY", "2024");
    try h.expectString(date, "2024-12-01", "MMMM", "December");
    try h.expectString(date, "2024-12-01", "\"YYYY\\\\MM\"", "2024\\\\12");
    try h.expectString(date, "", null, "");
    // more of dayjs's token set
    try h.expectString(date, "2024-12-01T22:05:09", "\"dddd, MMM Do YY h:mm:ss a Q [Week] WW GGGG\"", "Sunday, Dec 1st 24 10:05:09 pm 4 Week 48 2024");
    try h.expectString(date, "2024-12-01T22:05:09Z", "X x SSS Z ZZ", "1733090709 1733090709000 000 +00:00 +0000");
    try h.expectString(date, "2024-03-31", "\"[Week] WW, GGGG | w wo\"", "Week 13, 2024 | 14 14th");
    try h.expectString(date, "2024-12-01T10:30:00+02:00", "HH:mm", "08:30");
    try h.expectString(date, "January 5, 2023", "YYYY-MM-DD", "2023-01-05");
    // unparsable input warns and passes through
    h.warnings.clearRetainingCapacity();
    try h.expectString(date, "not-a-date", "YYYY", "not-a-date");
    try testing.expectEqual(@as(usize, 1), h.warnings.items.len);
}

test "date_modify filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(date_modify, "2024-12-01", "+1 year", "2025-12-01");
    try h.expectString(date_modify, "2024-12-01", "-2 months", "2024-10-01");
    try h.expectString(date_modify, "2024-12-01", "+5 days", "2024-12-06");
    try h.expectString(date_modify, "2024-12-15", "-1 week", "2024-12-08");
    try h.expectString(date_modify, "2024-12-01T22:00:00", "+4 hours", "2024-12-02");
    try h.expectString(date_modify, "2024-12-01", "\" +1 day \"", "2024-12-02");
    try h.expectString(date_modify, "2024-12-01", null, "2024-12-01");
    // end-of-month clamping
    try h.expectString(date_modify, "2024-01-31", "+1 month", "2024-02-29");
    try h.expectString(date_modify, "2024-02-29", "+1 year", "2025-02-28");
}

test "date_modify param validation" {
    var h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "+1 day", "-2 weeks", "+3 months", "-1 year", "+5 hours", "\"-1 day\"", "\" +1 day \"" }) |p| try expectValid(validateDateModifyParams, h, p);
    try expectInvalid(validateDateModifyParams, h, null, "requires");
    try expectInvalid(validateDateModifyParams, h, "tomorrow", "invalid format");
    try expectInvalid(validateDateModifyParams, h, "+5 parsecs", "invalid unit");
    try expectInvalid(validateDateModifyParams, h, "5 days", "invalid format");
}

test "duration filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(duration, "PT1868S", "H:mm:ss", "0:31:08");
    try h.expectString(duration, "PT60M", null, "01:00:00");
    try h.expectString(duration, "PT80M", null, "01:20:00");
    try h.expectString(duration, "PT1H30M", "HH:mm:ss", "01:30:00");
    try h.expectString(duration, "PT1H30M", null, "01:30:00");
    try h.expectString(duration, "PT30M", null, "30:00");
    try h.expectString(duration, "PT5M30S", null, "05:30");
    try h.expectString(duration, "3665", "H:mm:ss", "1:01:05");
    try h.expectString(duration, "PT6702S", "HH:mm:ss", "01:51:42");
    try h.expectString(duration, "90", "mm:ss", "01:30");
    try h.expectString(duration, "0", "mm:ss", "00:00");
    try h.expectString(duration, "invalid", null, "invalid");
}

test "strip_tags filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(tags.strip_tags, "<p>Hello <b>world</b>!</p>", null, "Hello world!");
    try h.expectString(tags.strip_tags, "<p>Hello <b>world</b>!</p>", "b", "Hello <b>world</b>!");
    const multi = try h.call(tags.strip_tags, "<p>Hello <b>world</b> <em>test</em>!</p>", "b, em", null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<b>") != null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<em>") != null);
    for ([_][]const u8{ "b, em", "\"b, em\"", "\"b\", \"em\"", "(\"b\", \"em\")" }) |p| {
        try h.expectString(tags.strip_tags, "<p><b>bold</b><em>emphasis</em></p>", p, "<b>bold</b><em>emphasis</em>");
    }
    try h.expectString(tags.strip_tags, "<div><p>text</p></div>", null, "text");
    try h.expectString(tags.strip_tags, "", null, "");
    try h.expectString(tags.strip_tags, "plain text", null, "plain text");
    try h.expectString(tags.strip_tags, "before<br/>after", null, "beforeafter");
    try h.expectString(tags.strip_tags, "a &amp; b &#65;&#x42; &lt;", null, "a & b AB <");
}

test "remove_tags filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(tags.remove_tags, "<p>Hello <b>world</b>!</p>", "b", "<p>Hello world!</p>");
    const multi = try h.call(tags.remove_tags, "<p>Hello <b>world</b> <em>test</em>!</p>", "b, em", null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<p>") != null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<b>") == null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<em>") == null);
    for ([_][]const u8{ "b, em", "\"b, em\"", "\"b\", \"em\"", "(\"b\", \"em\")" }) |p| {
        try h.expectString(tags.remove_tags, "<p><b>one</b><em>two</em></p>", p, "<p>onetwo</p>");
    }
    const keep = try h.call(tags.remove_tags, "<div><p><b>text</b></p></div>", "b", null);
    try testing.expect(std.mem.indexOf(u8, keep.string, "<div>") != null);
    try testing.expect(std.mem.indexOf(u8, keep.string, "<p>") != null);
    try h.expectString(tags.remove_tags, "", null, "");
    try h.expectString(tags.remove_tags, "<p>text</p>", "div", "<p>text</p>");
}

test "replace_tags filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(tags.replace_tags, "<strong>text</strong>", "\"strong\":\"h2\"", "<h2>text</h2>");
    for ([_][]const u8{ "\"strong\":\"h2\"", "strong:h2", "(\"strong\":\"h2\")" }) |p| {
        try h.expectString(tags.replace_tags, "<strong>text</strong>", p, "<h2>text</h2>");
    }
    try h.expectString(tags.replace_tags, "<strong>text</strong>", "strong", "text");
    try h.expectString(tags.replace_tags, "<b>bold</b><em>emphasis</em>", "b,em", "boldemphasis");
    try h.expectString(tags.replace_tags, "<b>bold</b><em>emphasis</em>", "b,\"em\":\"i\"", "bold<i>emphasis</i>");
    const attrs = try h.call(tags.replace_tags, "<strong class=\"bold\">text</strong>", "\"strong\":\"em\"", null);
    try testing.expect(std.mem.indexOf(u8, attrs.string, "<em") != null);
    try testing.expect(std.mem.indexOf(u8, attrs.string, "text") != null);
    try testing.expect(std.mem.indexOf(u8, attrs.string, "</em>") != null);
    try h.expectString(tags.replace_tags, "<strong class=\"bold\">text</strong>", "strong:em", "<em class=\"bold\">text</em>");
    const multi = try h.call(tags.replace_tags, "<b>one</b> and <b>two</b>", "\"b\":\"strong\"", null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<strong>one</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "<strong>two</strong>") != null);
    try h.expectString(tags.replace_tags, "", null, "");
    try h.expectString(tags.replace_tags, "<p>text</p>", "\"div\":\"span\"", "<p>text</p>");
    try testing.expectError(error.Runtime, h.call(tags.replace_tags, "<p>x</p>", "\"1bad\":\"span\"", null));
}

test "remove_attr filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(tags.remove_attr, "<div class=\"test\" id=\"example\">Content</div>", "class", "<div id=\"example\">Content</div>");
    const multi = try h.call(tags.remove_attr, "<div class=\"test\" id=\"example\" style=\"color:red\">Content</div>", "class, style", null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "id=\"example\"") != null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "class") == null);
    try testing.expect(std.mem.indexOf(u8, multi.string, "style") == null);
    for ([_][]const u8{ "class, style", "\"class, style\"", "\"class\", \"style\"", "(\"class\", \"style\")" }) |p| {
        try h.expectString(tags.remove_attr, "<p class=\"x\" style=\"y\" id=\"z\">text</p>", p, "<p id=\"z\">text</p>");
    }
    try h.expectString(tags.remove_attr, "", null, "");
    try h.expectString(tags.remove_attr, "<div id=\"test\">Content</div>", "class", "<div id=\"test\">Content</div>");
    const keep = try h.call(tags.remove_attr, "<a href=\"url\" target=\"_blank\">Link</a>", "target", null);
    try testing.expect(std.mem.indexOf(u8, keep.string, "href=\"url\"") != null);
    try h.expectString(tags.remove_attr, "<img src=a.png alt=x />", "alt", "<img src=a.png />");
}

test "strip_attr filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(tags.strip_attr, "<div class=\"test\" id=\"example\">Content</div>", null, "<div>Content</div>");
    const keep = try h.call(tags.strip_attr, "<div class=\"test\" id=\"example\">Content</div>", "id", null);
    try testing.expect(std.mem.indexOf(u8, keep.string, "id=\"example\"") != null);
    try testing.expect(std.mem.indexOf(u8, keep.string, "class=") == null);
    for ([_][]const u8{ "id, title", "\"id, title\"", "\"id\", \"title\"", "(\"id\", \"title\")" }) |p| {
        try h.expectString(tags.strip_attr, "<p class=\"x\" id=\"y\" title=\"z\">text</p>", p, "<p id=\"y\" title=\"z\">text</p>");
    }
    try h.expectString(tags.strip_attr, "<a href=\"url\" target=\"_blank\" rel=\"noopener\">Link</a>", null, "<a>Link</a>");
    try h.expectString(tags.strip_attr, "", null, "");
    try h.expectString(tags.strip_attr, "<p>text</p>", null, "<p>text</p>");
}

test "toFixed matches JavaScript" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    try testing.expectEqualStrings("3.00", try toFixed(a, 2.999, 2));
    try testing.expectEqualStrings("0.13", try toFixed(a, 0.125, 2));
    try testing.expectEqualStrings("-0.00", try toFixed(a, -0.001, 2));
    try testing.expectEqualStrings("1234", try toFixed(a, 1234, 0));
    try testing.expectEqualStrings("0.3000000000", try toFixed(a, 0.30000000000000004, 10));
    try testing.expectEqualStrings("1e+21", try toFixed(a, 1e21, 2));
    try testing.expectEqualStrings("0.00", try toFixed(a, 0, 2));
}
