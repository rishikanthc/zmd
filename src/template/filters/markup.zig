//! Filter group: markup — port of filters/markdown.ts, wikilink.ts, indent.ts,
//! list.ts, blockquote.ts, callout.ts, footnote.ts, fragment_link.ts,
//! image.ts and link.ts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const fu = @import("../filter_util.zig");
const pu = @import("../parser_utils.zig");
const js = @import("../js.zig");
const json = @import("../json.zig");
const jsops = @import("../jsops.zig");
const regex = @import("../regex.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter.Ctx;
const ParamValidation = filter.ParamValidation;

pub const Entry = struct { name: []const u8, filter: filter.Filter };

const Err = errors.Err;
const OOM = Allocator.Error;

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn isMultiline(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") != null;
}

fn isTabSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Apply `f(arena, c, s)` to every string in `v`, recursing into arrays and objects.
fn mapStrings(arena: Allocator, v: Value, c: anytype, comptime f: anytype) OOM!Value {
    switch (v) {
        .string => |s| return .{ .string = try f(arena, c, s) },
        .array => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |item, i| out[i] = try mapStrings(arena, item, c, f);
            return .{ .array = out };
        },
        .object => |o| {
            const n = try Object.create(arena);
            for (o.keys.items, o.vals.items) |k, val| try n.set(arena, k, try mapStrings(arena, val, c, f));
            return .{ .object = n };
        },
        else => return v,
    }
}

fn cat(arena: Allocator, parts: []const []const u8) OOM![]const u8 {
    return std.mem.concat(arena, u8, parts);
}

fn repeat(arena: Allocator, s: []const u8, n: usize) OOM![]const u8 {
    const out = try arena.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

/// Index where `value.trim()` starts.
fn trimmedStart(value: []const u8) usize {
    return value.len - js.trimStart(value).len;
}

fn wrapInline(arena: Allocator, value: []const u8, open: []const u8, close: []const u8) OOM![]const u8 {
    const content = js.trim(value);
    if (content.len == 0) return value;
    const start = trimmedStart(value);
    return cat(arena, &.{ value[0..start], open, content, close, value[start + content.len ..] });
}

/// Length of the longest run of backticks.
fn longestBacktickRun(s: []const u8) usize {
    var best: usize = 0;
    var cur: usize = 0;
    for (s) |c| {
        if (c == '`') {
            cur += 1;
            best = @max(best, cur);
        } else cur = 0;
    }
    return best;
}

/// Number of leading `[\t ]*\r?\n` groups; `end` receives the end of the last.
fn leadingBlankLines(s: []const u8, end: *usize) usize {
    var pos: usize = 0;
    var count: usize = 0;
    while (true) {
        var q = pos;
        while (q < s.len and isTabSpace(s[q])) q += 1;
        if (q + 1 < s.len and s[q] == '\r' and s[q + 1] == '\n') {
            q += 2;
        } else if (q < s.len and s[q] == '\n') {
            q += 1;
        } else break;
        count += 1;
        pos = q;
    }
    end.* = pos;
    return count;
}

/// Number of trailing `\r?\n[\t ]*` groups; `start` receives the start of the first.
fn trailingBlankLines(s: []const u8, start: *usize) usize {
    var pos: usize = s.len;
    var count: usize = 0;
    while (true) {
        var q = pos;
        while (q > 0 and isTabSpace(s[q - 1])) q -= 1;
        if (q > 0 and s[q - 1] == '\n') {
            q -= 1;
            if (q > 0 and s[q - 1] == '\r') q -= 1;
        } else break;
        count += 1;
        pos = q;
    }
    start.* = pos;
    return count;
}

const Padding = struct { leading: []const u8, content: []const u8, trailing: []const u8 };

fn splitBlankLinePadding(value: []const u8) Padding {
    var lead_end: usize = 0;
    _ = leadingBlankLines(value, &lead_end);
    const rest = value[lead_end..];
    var tstart: usize = rest.len;
    _ = trailingBlankLines(rest, &tstart);
    return .{ .leading = value[0..lead_end], .content = rest[0..tstart], .trailing = rest[tstart..] };
}

// ---------------------------------------------------------------------------
// Formatters (arena, ctx, string) -> string
// ---------------------------------------------------------------------------

fn fmtHeading(arena: Allocator, level: usize, value: []const u8) OOM![]const u8 {
    if (value.len == 0) return value;
    const prefix = try cat(arena, &.{ try repeat(arena, "#", level), " " });
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (pos <= value.len) {
        const nl = std.mem.indexOfScalarPos(u8, value, pos, '\n');
        var text_end = nl orelse value.len;
        if (nl != null and text_end > pos and value[text_end - 1] == '\r') text_end -= 1;
        const text = value[pos..text_end];
        if (js.trim(text).len != 0) try out.appendSlice(arena, prefix);
        try out.appendSlice(arena, text);
        if (nl) |n| {
            try out.appendSlice(arena, value[text_end .. n + 1]);
            pos = n + 1;
        } else break;
    }
    return out.items;
}

fn fmtEscapeMd(arena: Allocator, _: void, value: []const u8) OOM![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| {
        if (c > 32 and c < 127 and !std.ascii.isAlphanumeric(c)) try out.append(arena, '\\');
        try out.append(arena, c);
    }
    return out.items;
}

fn endsWithJsSpace(s: []const u8) bool {
    return js.trimEnd(s).len != s.len;
}

/// `/^([^\r\n]*\S)[\t ]*(\r?\n)(?=[^\r\n]*\S)/gm` -> `$1  $2`
fn fmtHardBreak(arena: Allocator, _: void, value: []const u8) OOM![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var p: usize = 0;
    while (p <= value.len) {
        const line_end = std.mem.indexOfAnyPos(u8, value, p, "\r\n") orelse break;
        var nl_end: usize = 0;
        if (value[line_end] == '\n') {
            nl_end = line_end + 1;
        } else if (line_end + 1 < value.len and value[line_end + 1] == '\n') {
            nl_end = line_end + 2;
        }
        if (nl_end != 0) {
            // The line without trailing tabs/spaces must end in a non-space.
            var body_end = line_end;
            while (body_end > p and isTabSpace(value[body_end - 1])) body_end -= 1;
            var ok = body_end > p and !endsWithJsSpace(value[p..body_end]);
            if (ok) {
                // Lookahead: the next line has some non-space character.
                var q = nl_end;
                ok = false;
                while (q < value.len and value[q] != '\r' and value[q] != '\n') {
                    const d = js.decodeAt(value, q);
                    if (!js.isJsSpace(d.cp)) {
                        ok = true;
                        break;
                    }
                    q += d.len;
                }
            }
            if (ok) {
                try out.appendSlice(arena, value[copied..body_end]);
                try out.appendSlice(arena, "  ");
                try out.appendSlice(arena, value[line_end..nl_end]);
                copied = nl_end;
                p = nl_end;
                continue;
            }
        }
        p = line_end + 1;
    }
    try out.appendSlice(arena, value[copied..]);
    return out.items;
}

const Marker = struct { open: []const u8, close: []const u8 };

fn fmtWrap(arena: Allocator, m: Marker, value: []const u8) OOM![]const u8 {
    return wrapInline(arena, value, m.open, m.close);
}

fn appendBlock(arena: Allocator, value: []const u8, block: []const u8) OOM![]const u8 {
    if (value.len == 0) return block;
    var st: usize = 0;
    const n = trailingBlankLines(value, &st);
    if (n >= 2) return cat(arena, &.{ value, block });
    if (n == 1) return cat(arena, &.{ value, "\n", block });
    return cat(arena, &.{ value, "\n\n", block });
}

fn prependBlock(arena: Allocator, value: []const u8, block: []const u8) OOM![]const u8 {
    if (value.len == 0) return block;
    var end: usize = 0;
    const n = leadingBlankLines(value, &end);
    if (n >= 2) return cat(arena, &.{ block, value });
    if (n == 1) return cat(arena, &.{ block, "\n", value });
    return cat(arena, &.{ block, "\n\n", value });
}

fn fmtHr(arena: Allocator, position: []const u8, item: []const u8) OOM![]const u8 {
    if (std.mem.eql(u8, position, "before")) return prependBlock(arena, item, "---");
    if (std.mem.eql(u8, position, "both")) return appendBlock(arena, try prependBlock(arena, item, "---"), "---");
    return appendBlock(arena, item, "---");
}

fn formatInlineCode(arena: Allocator, value: []const u8) OOM![]const u8 {
    const content = js.trim(value);
    if (content.len == 0) return value;
    const start = trimmedStart(value);
    const delim = try repeat(arena, "`", @max(1, longestBacktickRun(content) + 1));
    const padding: []const u8 = if (content[0] == '`' or content[content.len - 1] == '`') " " else "";
    return cat(arena, &.{ value[0..start], delim, padding, content, padding, delim, value[start + content.len ..] });
}

fn formatCodeBlock(arena: Allocator, value: []const u8, language: []const u8) OOM![]const u8 {
    if (value.len == 0) return value;
    const p = splitBlankLinePadding(value);
    if (p.content.len == 0) return value;
    const fence = try repeat(arena, "`", @max(3, longestBacktickRun(p.content) + 1));
    return cat(arena, &.{ p.leading, fence, language, "\n", p.content, "\n", fence, p.trailing });
}

fn formatMathBlock(arena: Allocator, value: []const u8) OOM![]const u8 {
    if (value.len == 0) return value;
    const p = splitBlankLinePadding(value);
    if (p.content.len == 0) return value;
    return cat(arena, &.{ p.leading, "$$\n", p.content, "\n$$", p.trailing });
}

/// `language == null` is `undefined` in the reference.
fn fmtCode(arena: Allocator, language: ?[]const u8, item: []const u8) OOM![]const u8 {
    if (language != null or isMultiline(item)) return formatCodeBlock(arena, item, language orelse "");
    return formatInlineCode(arena, item);
}

fn fmtCodeBlock(arena: Allocator, language: []const u8, item: []const u8) OOM![]const u8 {
    return formatCodeBlock(arena, item, language);
}

fn fmtMath(arena: Allocator, _: void, value: []const u8) OOM![]const u8 {
    if (isMultiline(value)) return formatMathBlock(arena, value);
    return wrapInline(arena, value, "$", "$");
}

fn fmtMathBlock(arena: Allocator, _: void, value: []const u8) OOM![]const u8 {
    return formatMathBlock(arena, value);
}

fn fmtComment(arena: Allocator, _: void, value: []const u8) OOM![]const u8 {
    if (value.len == 0) return value;
    if (!isMultiline(value)) return wrapInline(arena, value, "%%", "%%");
    const p = splitBlankLinePadding(value);
    if (p.content.len == 0) return value;
    return cat(arena, &.{ p.leading, "%%\n", p.content, "\n%%", p.trailing });
}

// ---------------------------------------------------------------------------
// Filters over inputValue + mapStringValues
// ---------------------------------------------------------------------------

fn input(ctx: *Ctx, value: []const u8) OOM!Value {
    return fu.inputValue(ctx, value, false);
}

fn heading(comptime level: usize) filter.FilterFn {
    return struct {
        fn call(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
            _ = param;
            return mapStrings(ctx.arena, try input(ctx, value), level, fmtHeading);
        }
    }.call;
}

fn simple(comptime f: anytype) filter.FilterFn {
    return struct {
        fn call(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
            _ = param;
            return mapStrings(ctx.arena, try input(ctx, value), {}, f);
        }
    }.call;
}

const escape_md = simple(fmtEscapeMd);
const hard_break = simple(fmtHardBreak);
const math = simple(fmtMath);
const math_block = simple(fmtMathBlock);
const comment = simple(fmtComment);

fn strike(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    _ = param;
    return mapStrings(ctx.arena, try input(ctx, value), Marker{ .open = "~~", .close = "~~" }, fmtWrap);
}

fn emphasis(ctx: *Ctx, value: []const u8, param: ?[]const u8, n: usize) Err!Value {
    const marker = (try pu.cleanScalarParam(ctx.arena, param)) orelse "*";
    const m = try repeat(ctx.arena, marker, n);
    return mapStrings(ctx.arena, try input(ctx, value), Marker{ .open = m, .close = m }, fmtWrap);
}

fn bold(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    return emphasis(ctx, value, param, 2);
}

fn italic(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    return emphasis(ctx, value, param, 1);
}

fn validateMarker(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    const marker = (try pu.cleanScalarParam(arena, param)) orelse return .{};
    if (std.mem.eql(u8, marker, "*") or std.mem.eql(u8, marker, "_")) return .{};
    return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid marker \"{s}\". Use \"*\" or \"_\"", .{marker}) };
}

const highlight_colors = [_]struct { []const u8, []const u8 }{
    .{ "red", "🔴" },
    .{ "orange", "🟠" },
    .{ "yellow", "🟡" },
    .{ "green", "🟢" },
    .{ "blue", "🔵" },
    .{ "purple", "🟣" },
};

/// `""` when there is no color; null for an unknown color.
fn resolveHighlightMarker(arena: Allocator, param: ?[]const u8) OOM!?[]const u8 {
    const color = (try pu.cleanScalarParam(arena, param)) orelse return "";
    for (highlight_colors) |c| if (std.mem.eql(u8, c[0], color)) return c[1];
    return null;
}

fn validateHighlight(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    if (try resolveHighlightMarker(arena, param) != null) return .{};
    const color = (try pu.cleanScalarParam(arena, param)) orelse "";
    return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid color \"{s}\". Use red, orange, yellow, green, blue, or purple", .{color}) };
}

fn highlight(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const marker = (try resolveHighlightMarker(ctx.arena, param)) orelse "";
    const open = try cat(ctx.arena, &.{ "==", marker });
    return mapStrings(ctx.arena, try input(ctx, value), Marker{ .open = open, .close = "==" }, fmtWrap);
}

fn validateHr(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    const position = (try pu.cleanScalarParam(arena, param)) orelse return .{};
    for ([_][]const u8{ "after", "before", "both" }) |p| if (std.mem.eql(u8, p, position)) return .{};
    return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid position \"{s}\". Use \"after\", \"before\", or \"both\"", .{position}) };
}

fn hr(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const position = (try pu.cleanScalarParam(ctx.arena, param)) orelse "after";
    return mapStrings(ctx.arena, try input(ctx, value), position, fmtHr);
}

fn validateCode(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    const language = (try pu.cleanScalarParam(arena, param)) orelse return .{};
    if (std.mem.indexOfAny(u8, language, "\r\n`") == null) return .{};
    return .{ .valid = false, .err = "language cannot contain newlines or backticks" };
}

fn code(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const language = try pu.cleanScalarParam(ctx.arena, param);
    return mapStrings(ctx.arena, try input(ctx, value), language, fmtCode);
}

fn code_block(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const language = (try pu.cleanScalarParam(ctx.arena, param)) orelse "";
    return mapStrings(ctx.arena, try input(ctx, value), language, fmtCodeBlock);
}

// ---------------------------------------------------------------------------
// indent
// ---------------------------------------------------------------------------

const MAX_INDENT_WIDTH = 1000;

/// The width when `param` is a valid indent width, else null.
fn indentWidth(arena: Allocator, param: []const u8) OOM!?usize {
    const width = (try pu.cleanScalarParam(arena, param)) orelse "";
    if (width.len == 0) return null;
    for (width) |c| if (!std.ascii.isDigit(c)) return null;
    const digits = std.mem.trimStart(u8, width, "0");
    if (digits.len > 4) return null;
    const n: usize = if (digits.len == 0) 0 else std.fmt.parseInt(usize, digits, 10) catch return null;
    return if (n <= MAX_INDENT_WIDTH) n else null;
}

fn validateIndent(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    if (try indentWidth(arena, p) != null) return .{};
    return .{ .valid = false, .err = "requires an integer from 0 to 1000 spaces (e.g., indent:2)" };
}

fn indent(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    var width: usize = 2;
    if (param) |p| {
        if (p.len > 0) width = (try indentWidth(ctx.arena, p)) orelse return .{ .string = value };
    }
    const prefix = try repeat(ctx.arena, " ", width);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == '\r' or value[i] == '\n') {
            try out.append(ctx.arena, value[i]);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfAnyPos(u8, value, i, "\r\n") orelse value.len;
        try out.appendSlice(ctx.arena, prefix);
        try out.appendSlice(ctx.arena, value[i..end]);
        i = end;
    }
    return .{ .string = out.items };
}

// ---------------------------------------------------------------------------
// list
// ---------------------------------------------------------------------------

const ListType = enum { bullet, numbered, task, numbered_task };

fn determineListType(option: ?[]const u8) ListType {
    const o = option orelse return .bullet;
    if (std.mem.eql(u8, o, "numbered")) return .numbered;
    if (std.mem.eql(u8, o, "task")) return .task;
    if (std.mem.eql(u8, o, "numbered-task")) return .numbered_task;
    return .bullet;
}

fn validateList(arena: Allocator, param: ?[]const u8) OOM!ParamValidation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    const option = try pu.cleanScalarParam(arena, p);
    if (option) |o| {
        for ([_][]const u8{ "numbered", "task", "numbered-task" }) |t| if (std.mem.eql(u8, t, o)) return .{};
    }
    return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid list type \"{s}\". Use \"numbered\", \"task\", or \"numbered-task\"", .{option orelse ""}) };
}

fn listItem(arena: Allocator, item: Value, ty: ListType, depth: usize) OOM![]const u8 {
    if (item == .array) return listArray(arena, item.array, ty, depth + 1);
    const prefix: []const u8 = switch (ty) {
        .numbered => "1. ",
        .task => "- [ ] ",
        .numbered_task => "1. [ ] ",
        .bullet => "- ",
    };
    return cat(arena, &.{ try repeat(arena, "\t", depth), prefix, try jsops.toString(arena, item) });
}

fn listArray(arena: Allocator, items: []const Value, ty: ListType, depth: usize) OOM![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(arena, '\n');
        const s = try listItem(arena, item, ty, depth);
        if (ty == .numbered or ty == .numbered_task) {
            var d: usize = 0;
            while (d < s.len and std.ascii.isDigit(s[d])) d += 1;
            if (d > 0) {
                try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{i + 1}));
                try out.appendSlice(arena, s[d..]);
                continue;
            }
        }
        try out.appendSlice(arena, s);
    }
    return out.items;
}

fn list(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const ty = determineListType(try pu.cleanScalarParam(ctx.arena, param));
    if (value.len == 0) return .{ .string = value };
    if (try parseOpt(ctx.arena, value)) |p| {
        if (p == .array) return fu.str(try listArray(ctx.arena, p.array, ty, 0));
        return fu.str(try listArray(ctx.arena, &.{p}, ty, 0));
    }
    return fu.str(try listItem(ctx.arena, .{ .string = value }, ty, 0));
}

/// JSON.parse, with failure as null.
fn parseOpt(arena: Allocator, text: []const u8) OOM!?Value {
    return json.parse(arena, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
}

// ---------------------------------------------------------------------------
// blockquote / callout / footnote
// ---------------------------------------------------------------------------

fn quoteString(arena: Allocator, s: []const u8, depth: usize) OOM![]const u8 {
    const prefix = try repeat(arena, "> ", depth);
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, prefix);
        try out.appendSlice(arena, line);
    }
    return out.items;
}

fn quoteArray(arena: Allocator, items: []const Value, depth: usize) OOM![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(arena, '\n');
        if (item == .array) {
            try out.appendSlice(arena, try quoteArray(arena, item.array, depth + 1));
        } else {
            try out.appendSlice(arena, try quoteString(arena, try jsops.toString(arena, item), depth));
        }
    }
    return out.items;
}

fn blockquote(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    _ = param;
    const a = ctx.arena;
    const parsed = (try parseOpt(a, value)) orelse return fu.str(try quoteString(a, value, 1));
    switch (parsed) {
        .array => |items| return fu.str(try quoteArray(a, items, 1)),
        .object => return fu.str(try quoteString(a, (try json.stringify(a, parsed, "  ")) orelse "", 1)),
        else => return fu.str(try quoteString(a, try jsops.toString(a, parsed), 1)),
    }
}

fn callout(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const a = ctx.arena;
    var ty: []const u8 = "info";
    var title: []const u8 = "";
    var fold: []const u8 = "";
    if (param) |p| {
        const params = try pu.splitParams(a, pu.unwrapParamList(p));
        if (params.len > 0) {
            const t = pu.unquoteParamToken(params[0]);
            if (t.len > 0) ty = t;
        }
        if (params.len > 1) {
            const t = pu.unquoteParamToken(params[1]);
            if (t.len > 0) title = t;
        }
        if (params.len > 2) {
            const f = try jsops.lowerAscii(a, pu.unquoteParamToken(params[2]));
            if (std.mem.eql(u8, f, "true")) fold = "-" else if (std.mem.eql(u8, f, "false")) fold = "+";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "> [!");
    try out.appendSlice(a, ty);
    try out.append(a, ']');
    try out.appendSlice(a, fold);
    if (title.len > 0) {
        try out.append(a, ' ');
        try out.appendSlice(a, title);
    }
    try out.append(a, '\n');
    try out.appendSlice(a, try quoteString(a, value, 1));
    return fu.str(out.items);
}

fn footnoteId(arena: Allocator, key: []const u8) OOM![]const u8 {
    // .replace(/([a-z])([A-Z])/g, '$1-$2')
    var s1: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < key.len) {
        if (i + 1 < key.len and key[i] >= 'a' and key[i] <= 'z' and key[i + 1] >= 'A' and key[i + 1] <= 'Z') {
            try s1.appendSlice(arena, &.{ key[i], '-', key[i + 1] });
            i += 2;
        } else {
            try s1.append(arena, key[i]);
            i += 1;
        }
    }
    // .replace(/[\s_]+/g, '-')
    var s2: std.ArrayList(u8) = .empty;
    i = 0;
    var in_run = false;
    while (i < s1.items.len) {
        const d = js.decodeAt(s1.items, i);
        if (d.cp == '_' or js.isJsSpace(d.cp)) {
            if (!in_run) try s2.append(arena, '-');
            in_run = true;
        } else {
            in_run = false;
            try s2.appendSlice(arena, s1.items[i .. i + d.len]);
        }
        i += d.len;
    }
    return jsops.lowerAscii(arena, s2.items);
}

fn footnote(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    _ = param;
    const a = ctx.arena;
    if (value.len == 0) return .{ .string = value };
    const data = (try parseOpt(a, value)) orelse return .{ .string = value };
    var out: std.ArrayList(u8) = .empty;
    switch (data) {
        .array => |items| {
            for (items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(a, "\n\n");
                try out.appendSlice(a, try std.fmt.allocPrint(a, "[^{d}]: {s}", .{ i + 1, try jsops.toString(a, item) }));
            }
        },
        .object => |o| {
            for (o.keys.items, o.vals.items, 0..) |k, v, i| {
                if (i > 0) try out.appendSlice(a, "\n\n");
                try out.appendSlice(a, try std.fmt.allocPrint(a, "[^{s}]: {s}", .{ try footnoteId(a, k), try jsops.toString(a, v) }));
            }
        },
        else => return .{ .string = value },
    }
    return fu.str(out.items);
}

// ---------------------------------------------------------------------------
// link / image / wikilink / embed
// ---------------------------------------------------------------------------

/// string-utils.ts escapeMarkdown
fn escapeMarkdown(arena: Allocator, s: []const u8) OOM![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '&' => try out.appendSlice(arena, "&amp;"),
            '\\', '`', '*', '_', '[', ']', '<', '>' => try out.appendSlice(arena, &.{ '\\', c }),
            '\r' => {
                try out.append(arena, ' ');
                if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
            },
            '\n' => try out.append(arena, ' '),
            else => try out.append(arena, c),
        }
    }
    return out.items;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Is `s[i..]` (after '&') a character-reference body followed by ';'?
fn isCharRef(s: []const u8, i: usize) bool {
    const j = i;
    if (j < s.len and s[j] == '#') {
        if (j + 1 < s.len and (s[j + 1] == 'x' or s[j + 1] == 'X')) {
            var k = j + 2;
            const st = k;
            while (k < s.len and std.ascii.isHex(s[k])) k += 1;
            if (k > st and k < s.len and s[k] == ';') return true;
        }
        var k = j + 1;
        const st = k;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
        return k > st and k < s.len and s[k] == ';';
    }
    if (j < s.len and std.ascii.isAlphabetic(s[j])) {
        var k = j + 1;
        const st = k;
        while (k < s.len and std.ascii.isAlphanumeric(s[k])) k += 1;
        return k > st and k < s.len and s[k] == ';';
    }
    return false;
}

/// string-utils.ts markdownDestination
fn markdownDestination(arena: Allocator, value: []const u8) OOM![]const u8 {
    var normalized: std.ArrayList(u8) = .empty;
    for (value) |c| if (c > 0x20 and c != 0x7f) try normalized.append(arena, c);
    for ([_][]const u8{ "javascript:", "vbscript:", "data:" }) |p| {
        if (startsWithIgnoreCase(normalized.items, p)) return "";
    }
    var out: std.ArrayList(u8) = .empty;
    for (value, 0..) |c, i| {
        if (c == '&' and isCharRef(value, i + 1)) {
            try out.appendSlice(arena, "%26");
        } else if (c <= 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "()[]<>\\\"`", c) != null) {
            try out.appendSlice(arena, &.{ '%', std.fmt.digitToChar(c >> 4, .upper), std.fmt.digitToChar(c & 15, .upper) });
        } else try out.append(arena, c);
    }
    return out.items;
}

const RefKind = enum { link, image, wiki, embed };

fn refEntry(arena: Allocator, kind: RefKind, key: []const u8, v: Value) OOM![]const u8 {
    const vs = try jsops.toString(arena, v);
    return switch (kind) {
        .link => cat(arena, &.{ "[", try escapeMarkdown(arena, vs), "](", try markdownDestination(arena, key), ")" }),
        .image => cat(arena, &.{ "![", try escapeMarkdown(arena, vs), "](", try markdownDestination(arena, key), ")" }),
        .wiki => cat(arena, &.{ "[[", key, "|", vs, "]]" }),
        .embed => cat(arena, &.{ "![[", key, "|", vs, "]]" }),
    };
}

fn refItem(arena: Allocator, kind: RefKind, label: []const u8, item: []const u8) OOM![]const u8 {
    return switch (kind) {
        .link => cat(arena, &.{ "[", label, "](", try markdownDestination(arena, item), ")" }),
        .image => cat(arena, &.{ "![", label, "](", try markdownDestination(arena, item), ")" }),
        .wiki => if (label.len > 0) cat(arena, &.{ "[[", item, "|", label, "]]" }) else cat(arena, &.{ "[[", item, "]]" }),
        .embed => if (label.len > 0) cat(arena, &.{ "![[", item, "|", label, "]]" }) else cat(arena, &.{ "![[", item, "]]" }),
    };
}

/// `processObject`: Object.entries mapped, nested collections flattened.
fn processObject(arena: Allocator, kind: RefKind, v: Value, out: *std.ArrayList([]const u8)) OOM!void {
    switch (v) {
        .object => |o| for (o.keys.items, o.vals.items) |k, val| {
            if (val == .object or val == .array) {
                try processObject(arena, kind, val, out);
            } else try out.append(arena, try refEntry(arena, kind, k, val));
        },
        .array => |items| for (items, 0..) |val, i| {
            if (val == .object or val == .array) {
                try processObject(arena, kind, val, out);
            } else try out.append(arena, try refEntry(arena, kind, try std.fmt.allocPrint(arena, "{d}", .{i}), val));
        },
        else => {},
    }
}

fn isCollection(v: Value) bool {
    return v == .object or v == .array;
}

fn labelParam(param: ?[]const u8, default: []const u8) []const u8 {
    if (param) |p| {
        if (p.len > 0) return pu.unquoteScalarParam(p) orelse default;
    }
    return default;
}

fn link(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const a = ctx.arena;
    if (js.trim(value).len == 0) return .{ .string = value };
    const label = try escapeMarkdown(a, labelParam(param, "link"));
    const data = (try parseOpt(a, value)) orelse return fu.str(try refItem(a, .link, label, value));
    var out: std.ArrayList(u8) = .empty;
    switch (data) {
        .array => |items| {
            for (items, 0..) |item, i| {
                if (i > 0) try out.append(a, '\n');
                if (isCollection(item)) {
                    // The reference joins a nested result array with its default ",".
                    var parts: std.ArrayList([]const u8) = .empty;
                    try processObject(a, .link, item, &parts);
                    for (parts.items, 0..) |p, j| {
                        if (j > 0) try out.append(a, ',');
                        try out.appendSlice(a, p);
                    }
                } else if (jsops.isTruthy(item)) {
                    try out.appendSlice(a, try refItem(a, .link, label, try jsops.toString(a, item)));
                }
            }
        },
        .object => {
            var parts: std.ArrayList([]const u8) = .empty;
            try processObject(a, .link, data, &parts);
            for (parts.items, 0..) |p, j| {
                if (j > 0) try out.append(a, '\n');
                try out.appendSlice(a, p);
            }
        },
        else => return .{ .string = value },
    }
    return fu.str(out.items);
}

fn image(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const a = ctx.arena;
    if (js.trim(value).len == 0) return .{ .string = value };
    const alt = try escapeMarkdown(a, labelParam(param, ""));
    const data = (try parseOpt(a, value)) orelse return fu.str(try refItem(a, .image, alt, value));
    var parts: std.ArrayList([]const u8) = .empty;
    switch (data) {
        .array => |items| for (items) |item| {
            if (isCollection(item)) {
                try processObject(a, .image, item, &parts);
            } else if (jsops.isTruthy(item)) {
                try parts.append(a, try refItem(a, .image, alt, try jsops.toString(a, item)));
            } else try parts.append(a, "");
        },
        .object => try processObject(a, .image, data, &parts),
        else => return .{ .string = value },
    }
    return fu.strArray(a, parts.items);
}

fn wikiReference(ctx: *Ctx, str: []const u8, param: ?[]const u8, kind: RefKind) Err!Value {
    const a = ctx.arena;
    if (js.trim(str).len == 0) return .{ .string = str };
    const alias = labelParam(param, "");
    const data = (try parseOpt(a, str)) orelse return fu.str(try refItem(a, kind, alias, str));
    var parts: std.ArrayList([]const u8) = .empty;
    switch (data) {
        .array => |items| for (items) |item| {
            if (isCollection(item)) {
                try processObject(a, kind, item, &parts);
            } else if (jsops.isTruthy(item)) {
                try parts.append(a, try refItem(a, kind, alias, try jsops.toString(a, item)));
            } else try parts.append(a, "");
        },
        .object => try processObject(a, kind, data, &parts),
        else => return .{ .string = str },
    }
    return fu.str((try json.stringify(a, try fu.strArray(a, parts.items), "")) orelse "");
}

fn refValue(ctx: *Ctx, value: []const u8, param: ?[]const u8, kind: RefKind) Err!Value {
    if (ctx.raw_value) |rv| {
        if (rv == .array) {
            const s = (try json.stringify(ctx.arena, rv, "")) orelse "";
            return wikiReference(ctx, s, param, kind);
        }
    }
    return wikiReference(ctx, value, param, kind);
}

fn wikilink(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    return refValue(ctx, value, param, .wiki);
}

fn embed(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    return refValue(ctx, value, param, .embed);
}

// ---------------------------------------------------------------------------
// fragment_link (with a local strip_md)
// ---------------------------------------------------------------------------

const WIKI_REPL = "\x00wiki";

/// `s.replace(/pattern/g[m], tmpl)` with `$1`/`$2` templates. Patterns get
/// `(*ANYCRLF)` so `.`, `^` and `$` treat \r and \n as line ends like JavaScript.
fn sub(arena: Allocator, comptime pattern: []const u8, multiline: bool, s: []const u8, tmpl: []const u8) OOM![]const u8 {
    var re = switch (try regex.compile(arena, "(*ANYCRLF)" ++ pattern, .{ .multiline = multiline })) {
        .ok => |r| r,
        .err => return s,
    };
    defer re.deinit();
    var out: std.ArrayList(u8) = .empty;
    var last: usize = 0;
    var pos: usize = 0;
    while (pos <= s.len) {
        const m = re.exec(s, pos) orelse break;
        try out.appendSlice(arena, s[last..m.start()]);
        if (std.mem.eql(u8, tmpl, WIKI_REPL)) {
            const p2 = m.group(2) orelse "";
            try out.appendSlice(arena, if (p2.len > 0) p2 else (m.group(1) orelse ""));
        } else {
            var i: usize = 0;
            while (i < tmpl.len) : (i += 1) {
                if (tmpl[i] == '$' and i + 1 < tmpl.len and std.ascii.isDigit(tmpl[i + 1])) {
                    try out.appendSlice(arena, m.group(tmpl[i + 1] - '0') orelse "");
                    i += 1;
                } else try out.append(arena, tmpl[i]);
            }
        }
        last = m.end();
        pos = m.end();
        if (m.end() == m.start()) {
            if (pos >= s.len) break;
            pos += js.decodeAt(s, pos).len;
        }
    }
    try out.appendSlice(arena, s[last..]);
    return out.items;
}

fn stripMd(arena: Allocator, str_in: []const u8) OOM![]const u8 {
    var s = str_in;
    s = try sub(arena, "!\\[([^\\]]*)\\]\\([^\\)]+\\)", false, s, "");
    s = try sub(arena, "!\\[\\[([^\\]]+)\\]\\]", false, s, "");
    s = try sub(arena, "\\[([^\\]]+)\\]\\([^\\)]+\\)", false, s, "$1");
    s = try sub(arena, "https?://\\S+", false, s, "");
    s = try sub(arena, "(\\*\\*|__)(.*?)\\1", false, s, "$2");
    s = try sub(arena, "(\\*|_)(.*?)\\1", false, s, "$2");
    s = try sub(arena, "==(.*?)==", false, s, "$1");
    s = try sub(arena, "^#+\\s+", true, s, "");
    s = try sub(arena, "`([^`]+)`", false, s, "$1");
    s = try sub(arena, "```[\\s\\S]*?```", false, s, "");
    s = try sub(arena, "~~(.*?)~~", false, s, "$1");
    s = try sub(arena, "^[-*+] (\\[[x ]\\] )?", true, s, "");
    s = try sub(arena, "^([-*_]){3,}\\s*$", true, s, "");
    s = try sub(arena, "^>\\s+", true, s, "");
    s = try sub(arena, "\\|.*\\|", false, s, "");
    s = try sub(arena, "([~^])([A-Za-z0-9_]+)\\1", false, s, "$2");
    s = try sub(arena, ":[a-z_]+:", false, s, "");
    s = try sub(arena, "<[^>]+>", false, s, "");
    s = try sub(arena, "\\[\\s*\\]", false, s, "");
    s = try sub(arena, "\\[\\^[^\\]]+\\]", false, s, "");
    s = try sub(arena, "^\\*\\[[^\\]]+\\]:.+$", true, s, "");
    s = try sub(arena, "\\[\\[([^\\]|]+)\\|?([^\\]]*)\\]\\]", false, s, WIKI_REPL);
    s = try sub(arena, "\\n{3,}", false, s, "\n\n");
    return js.trim(s);
}

/// encodeURIComponent; null where JavaScript throws (lone surrogates).
fn encodeURIComponent(arena: Allocator, s: []const u8) OOM!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.!~*'()", c) != null) {
            try out.append(arena, c);
        } else {
            if (c == 0xED and i + 1 < s.len and s[i + 1] >= 0xA0) return null;
            try out.appendSlice(arena, &.{ '%', std.fmt.digitToChar(c >> 4, .upper), std.fmt.digitToChar(c & 15, .upper) });
        }
    }
    return out.items;
}

/// `"#:~:text=" + ...` for the (string) selected text; null on URIError.
fn textFragmentUrl(arena: Allocator, selected: []const u8) OOM!?[]const u8 {
    const text = try stripMd(arena, selected);
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var start: ?usize = null;
    while (i < text.len) {
        const d = js.decodeAt(text, i);
        if (js.isJsSpace(d.cp)) {
            if (start) |st| try words.append(arena, text[st..i]);
            start = null;
        } else if (start == null) start = i;
        i += d.len;
    }
    if (start) |st| try words.append(arena, text[st..]);
    const w = words.items;
    var start_text: []const u8 = undefined;
    var end_text: ?[]const u8 = null;
    if (w.len > 10) {
        start_text = try std.mem.join(arena, " ", w[0..5]);
        end_text = try std.mem.join(arena, " ", w[w.len - 5 ..]);
    } else start_text = try std.mem.join(arena, " ", w);
    const es = (try encodeURIComponent(arena, start_text)) orelse return null;
    if (end_text) |e| {
        const ee = (try encodeURIComponent(arena, e)) orelse return null;
        return try cat(arena, &.{ "#:~:text=", es, ",", ee });
    }
    return try cat(arena, &.{ "#:~:text=", es });
}

fn hasLineTerminator(s: []const u8) bool {
    if (std.mem.indexOfAny(u8, s, "\r\n") != null) return true;
    return std.mem.indexOf(u8, s, "\u{2028}") != null or std.mem.indexOf(u8, s, "\u{2029}") != null;
}

fn schemeAt(s: []const u8, i: usize) bool {
    const r = s[i..];
    return std.mem.startsWith(u8, r, "http://") or std.mem.startsWith(u8, r, "https://") or std.mem.startsWith(u8, r, "file://");
}

fn single(arena: Allocator, s: []const u8) OOM!Value {
    return fu.strArray(arena, &.{s});
}

fn fragment_link(ctx: *Ctx, str: []const u8, param_in: ?[]const u8) Err!Value {
    const a = ctx.arena;
    const p0 = param_in orelse return single(a, str);
    if (p0.len == 0 or js.trim(str).len == 0) return single(a, str);

    var param = p0;
    if (param.len >= 2 and (param[0] == '"' or param[0] == '\'') and param[param.len - 1] == param[0]) {
        param = param[1 .. param.len - 1];
    }

    // /^(.*?):?((https?:\/\/|file:\/\/).*$)/
    var linktext: []const u8 = "link";
    var source_url: []const u8 = param;
    if (!hasLineTerminator(param)) {
        var found: ?usize = null;
        var k: usize = 0;
        while (k < param.len) : (k += 1) {
            if (param[k] == ':' and k + 1 < param.len and schemeAt(param, k + 1)) {
                source_url = param[k + 1 ..];
                found = k;
                break;
            }
            if (schemeAt(param, k)) {
                source_url = param[k..];
                found = k;
                break;
            }
        }
        if (found) |f| {
            var lt: std.ArrayList(u8) = .empty;
            for (js.trim(param[0..f])) |c| if (c != '"' and c != '\'') try lt.append(a, c);
            if (lt.items.len > 0) linktext = lt.items;
        }
    }

    const data = (try parseOpt(a, str)) orelse return single(a, str);
    var out: std.ArrayList(Value) = .empty;
    switch (data) {
        .array => |items| for (items) |item| {
            if (item == .object and item.object.has("text")) {
                const t = item.object.get("text").?;
                // The reference throws (caught: pass-through) for a non-string text.
                if (t != .string) return single(a, str);
                const frag = (try textFragmentUrl(a, t.string)) orelse return single(a, str);
                const n = try Object.create(a);
                for (item.object.keys.items, item.object.vals.items) |k, v| try n.set(a, k, v);
                try n.set(a, "text", fu.str(try cat(a, &.{ t.string, " [", linktext, "](", source_url, frag, ")" })));
                try out.append(a, .{ .object = n });
            } else {
                const s = try jsops.toString(a, item);
                const frag = (try textFragmentUrl(a, s)) orelse return single(a, str);
                try out.append(a, fu.str(try cat(a, &.{ s, " [", linktext, "](", source_url, frag, ")" })));
            }
        },
        .object => |o| for (o.vals.items) |v| {
            const s = try jsops.toString(a, v);
            const frag = (try textFragmentUrl(a, s)) orelse return single(a, str);
            try out.append(a, fu.str(try cat(a, &.{ s, " [", linktext, "](", source_url, frag, ")" })));
        },
        .string => |s| {
            const frag = (try textFragmentUrl(a, s)) orelse return single(a, str);
            try out.append(a, fu.str(try cat(a, &.{ s, " [", linktext, "](", source_url, frag, ")" })));
        },
        else => return single(a, str),
    }
    return .{ .array = out.items };
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

pub const entries = [_]Entry{
    .{ .name = "blockquote", .filter = .{ .func = blockquote } },
    .{ .name = "bold", .filter = .{ .func = bold, .validate = validateMarker, .example = "bold:_" } },
    .{ .name = "callout", .filter = .{ .func = callout, .example = "callout:info" } },
    .{ .name = "code", .filter = .{ .func = code, .validate = validateCode, .example = "code:\"typescript\"" } },
    .{ .name = "code_block", .filter = .{ .func = code_block, .validate = validateCode, .example = "code_block:\"typescript\"" } },
    .{ .name = "comment", .filter = .{ .func = comment } },
    .{ .name = "embed", .filter = .{ .func = embed, .example = "embed:\"Preview\"" } },
    .{ .name = "escape_md", .filter = .{ .func = escape_md } },
    .{ .name = "footnote", .filter = .{ .func = footnote } },
    .{ .name = "fragment_link", .filter = .{ .func = fragment_link } },
    .{ .name = "h1", .filter = .{ .func = heading(1) } },
    .{ .name = "h2", .filter = .{ .func = heading(2) } },
    .{ .name = "h3", .filter = .{ .func = heading(3) } },
    .{ .name = "h4", .filter = .{ .func = heading(4) } },
    .{ .name = "h5", .filter = .{ .func = heading(5) } },
    .{ .name = "h6", .filter = .{ .func = heading(6) } },
    .{ .name = "hard_break", .filter = .{ .func = hard_break } },
    .{ .name = "highlight", .filter = .{ .func = highlight, .validate = validateHighlight, .example = "highlight:blue" } },
    .{ .name = "hr", .filter = .{ .func = hr, .validate = validateHr, .example = "hr:before" } },
    .{ .name = "image", .filter = .{ .func = image } },
    .{ .name = "indent", .filter = .{ .func = indent, .validate = validateIndent, .example = "indent:2" } },
    .{ .name = "italic", .filter = .{ .func = italic, .validate = validateMarker, .example = "italic:_" } },
    .{ .name = "link", .filter = .{ .func = link } },
    .{ .name = "list", .filter = .{ .func = list, .validate = validateList, .example = "list:numbered" } },
    .{ .name = "math", .filter = .{ .func = math } },
    .{ .name = "math_block", .filter = .{ .func = math_block } },
    .{ .name = "strike", .filter = .{ .func = strike } },
    .{ .name = "wikilink", .filter = .{ .func = wikilink } },
};

test {
    _ = @import("markup_test.zig");
}

/// Return a reason when a differential-test mismatch is a documented divergence
/// (see docs/template-divergences.md); null otherwise.
pub fn knownDivergence(template: []const u8, variables_json: []const u8, filters: []const []const u8) ?[]const u8 {
    _ = .{ template, variables_json, filters };
    return null;
}
