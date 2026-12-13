//! Filter group: text (case conversion, trimming, truncation, escaping, regex
//! based replace/split, and the `template` filter).

const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter.zig");
const errors = @import("../errors.zig");
const fu = @import("../filter_util.zig");
const pu = @import("../parser_utils.zig");
const js = @import("../js.zig");
const jsops = @import("../jsops.zig");
const json = @import("../json.zig");
const regex = @import("../regex.zig");
const uc = @import("../unicode_case.zig");
const text_regex = @import("text_regex.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;
const Ctx = filter.Ctx;
const Err = errors.Err;
const Validation = filter.ParamValidation;

pub const Entry = struct { name: []const u8, filter: filter.Filter };

pub const entries = [_]Entry{
    .{ .name = "camel", .filter = .{ .func = camel } },
    .{ .name = "capitalize", .filter = .{ .func = capitalize } },
    .{ .name = "decode_uri", .filter = .{ .func = decode_uri } },
    .{ .name = "encode_uri", .filter = .{ .func = encode_uri } },
    .{ .name = "kebab", .filter = .{ .func = kebab } },
    .{ .name = "lower", .filter = .{ .func = lower } },
    .{ .name = "pascal", .filter = .{ .func = pascal } },
    .{ .name = "replace", .filter = .{ .func = replace, .validate = validateReplaceParams, .example = "replace:\"old\":\"new\"" } },
    .{ .name = "safe_name", .filter = .{ .func = safe_name, .validate = validateSafeNameParams, .example = "safe_name:windows" } },
    .{ .name = "snake", .filter = .{ .func = snake } },
    .{ .name = "split", .filter = .{ .func = split, .example = "split:\",\"" } },
    .{ .name = "strip_md", .filter = .{ .func = strip_md } },
    .{ .name = "stripmd", .filter = .{ .func = strip_md } },
    .{ .name = "template", .filter = .{ .func = template, .validate = validateTemplateParams, .example = "template:\"${name}\"" } },
    .{ .name = "title", .filter = .{ .func = title } },
    .{ .name = "trim", .filter = .{ .func = trim } },
    .{ .name = "truncate", .filter = .{ .func = truncate, .validate = validateTruncateParams, .example = "truncate:(100, \"…\")" } },
    .{ .name = "truncatewords", .filter = .{ .func = truncatewords, .validate = validateTruncatewordsParams, .example = "truncatewords:(20, \"…\")" } },
    .{ .name = "uncamel", .filter = .{ .func = uncamel } },
    .{ .name = "unescape", .filter = .{ .func = unescape } },
    .{ .name = "upper", .filter = .{ .func = upper } },
};

/// Return a reason when a differential-test mismatch is a documented divergence
/// (see docs/template-divergences.md); null otherwise.
pub fn knownDivergence(template_src: []const u8, variables_json: []const u8, filters: []const []const u8) ?[]const u8 {
    const split_chars = usesAny(filters, &.{"split"}) and std.mem.indexOf(u8, template_src, "split:") == null;
    if (usesAny(filters, &.{ "replace", "split" }) and hasAstral(variables_json) and
        (split_chars or canMatchEmptyOrAnyChar(template_src) or
            std.mem.indexOf(u8, template_src, "[^]") != null or std.mem.indexOf(u8, template_src, "\\B") != null or
            std.mem.indexOf(u8, template_src, "(?:)") != null))
    {
        return "regex/split: JavaScript splits and matches an astral character as two UTF-16 units (empty matches and split('') fall between the halves, producing lone surrogates); the port treats it as one code point";
    }
    if (usesAny(filters, &.{"safe_name"}) and hasAstral(variables_json)) {
        return "safe_name: the 245-character cut counts code points (JavaScript cuts UTF-16 units, possibly splitting a surrogate pair)";
    }
    return null;
}

fn hasAstral(s: []const u8) bool {
    for (s) |c| if (c >= 0xF0) return true;
    return false;
}

fn usesAny(filters: []const []const u8, names: []const []const u8) bool {
    for (filters) |f| for (names) |n| if (std.mem.eql(u8, f, n)) return true;
    return false;
}

/// Patterns that can match the empty string or a single arbitrary character.
fn canMatchEmptyOrAnyChar(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?.") != null or std.mem.indexOf(u8, s, "\"\"") != null or
        std.mem.indexOf(u8, s, "{0") != null;
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

const empty_anchor = "\x00";

/// An empty slice whose pointer is a real address: PCRE2 computes `subject - 1`,
/// which is undefined behaviour (and trips UBSan) for Zig's dangling empty slices.
fn regexSubject(s: []const u8) []const u8 {
    return if (s.len == 0) empty_anchor[0..0] else s;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isLineTerminator(cp: u21) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

/// Replace every occurrence of the (non-empty) literal `needle`.
fn replaceAllLiteral(arena: Allocator, s: []const u8, needle: []const u8, with: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, s, needle) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, needle)) |at| {
        try out.appendSlice(arena, s[i..at]);
        try out.appendSlice(arena, with);
        i = at + needle.len;
    }
    try out.appendSlice(arena, s[i..]);
    return out.items;
}

/// `JSON.parse(text)` or null when it is not valid JSON.
fn tryParseJson(arena: Allocator, text: []const u8) Allocator.Error!?Value {
    return json.parse(arena, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
}

/// The end index `slice(0, end)` uses for a numeric end on a sequence of `len`.
fn sliceEnd(len: usize, end: f64) usize {
    if (std.math.isNan(end)) return 0;
    const t = @trunc(end);
    const l: f64 = @floatFromInt(len);
    if (t < 0) return @intFromFloat(@max(l + t, 0));
    return @intFromFloat(@min(t, l));
}

/// Append the upper case of the decoded character `d` (raw bytes `bytes`).
fn appendUpperDecoded(arena: Allocator, out: *std.ArrayList(u8), d: anytype, bytes: []const u8) Allocator.Error!void {
    if (d.len == 1 and d.cp >= 0x80) {
        try out.appendSlice(arena, bytes);
    } else try uc.appendUpper(arena, out, d.cp);
}

// ---------------------------------------------------------------------------
// upper / lower / capitalize / title
// ---------------------------------------------------------------------------

fn upper(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return fu.str(try uc.upper(ctx.arena, value));
}

fn lower(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return fu.str(try uc.lower(ctx.arena, value));
}

fn capitalizeString(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len == 0) return s;
    const d = js.decodeAt(s, 0);
    var out: std.ArrayList(u8) = .empty;
    try appendUpperDecoded(arena, &out, d, s[0..d.len]);
    try out.appendSlice(arena, try uc.lower(arena, s[d.len..]));
    return out.items;
}

/// Apply `f` to every string and every object key (capitalize / title).
fn mapKeysAndStrings(arena: Allocator, v: Value, comptime f: fn (Allocator, []const u8) Allocator.Error![]const u8) Allocator.Error!Value {
    switch (v) {
        .string => |s| return .{ .string = try f(arena, s) },
        .array => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |item, i| out[i] = try mapKeysAndStrings(arena, item, f);
            return .{ .array = out };
        },
        .object => |o| {
            const n = try Object.create(arena);
            for (o.keys.items, o.vals.items) |k, val| try n.set(arena, try f(arena, k), try mapKeysAndStrings(arena, val, f));
            return .{ .object = n };
        },
        else => return v,
    }
}

fn capitalize(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (try tryParseJson(arena, value)) |parsed| {
        const mapped = try mapKeysAndStrings(arena, parsed, capitalizeString);
        return fu.str(try fu.toJson(arena, mapped));
    }
    return fu.str(try capitalizeString(arena, value));
}

const lowercase_words = [_][]const u8{ "a", "an", "the", "and", "but", "or", "for", "nor", "on", "at", "to", "from", "by", "in", "of" };

fn toTitleCase(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    // str.split(/\s+/).map(...).join(' ')
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var index: usize = 0;
    while (true) {
        var end = start;
        var next_start: usize = s.len;
        var at_end = true;
        while (end < s.len) {
            const d = js.decodeAt(s, end);
            if (js.isJsSpace(d.cp)) {
                var j = end;
                while (j < s.len) {
                    const e = js.decodeAt(s, j);
                    if (!js.isJsSpace(e.cp)) break;
                    j += e.len;
                }
                next_start = j;
                at_end = false;
                break;
            }
            end += d.len;
        }
        const word = s[start..end];
        if (index != 0) try out.append(arena, ' ');
        var done = false;
        if (index != 0) {
            const lw = try uc.lower(arena, word);
            for (lowercase_words) |w| if (std.mem.eql(u8, w, lw)) {
                try out.appendSlice(arena, lw);
                done = true;
                break;
            };
        }
        if (!done) try out.appendSlice(arena, try capitalizeString(arena, word));
        if (at_end) break;
        index += 1;
        start = next_start;
    }
    return out.items;
}

fn title(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    if (try tryParseJson(arena, value)) |parsed| {
        const mapped = try mapKeysAndStrings(arena, parsed, toTitleCase);
        return fu.str(try fu.toJson(arena, mapped));
    }
    return fu.str(try toTitleCase(arena, value));
}

// ---------------------------------------------------------------------------
// camel / pascal / kebab / snake / uncamel
// ---------------------------------------------------------------------------

fn isSep(cp: u21) bool {
    return js.isJsSpace(cp) or cp == '_' or cp == '-';
}

fn camel(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    // replace(/(?:^\w|[A-Z]|\b\w)/g, (letter, index) => index === 0 ? lower : upper)
    var step1: std.ArrayList(u8) = .empty;
    try step1.ensureTotalCapacity(arena, value.len);
    for (value, 0..) |c, i| {
        if (isWordByte(c) and (i == 0 or std.ascii.isUpper(c) or !isWordByte(value[i - 1]))) {
            step1.appendAssumeCapacity(if (i == 0) std.ascii.toLower(c) else std.ascii.toUpper(c));
        } else step1.appendAssumeCapacity(c);
    }
    // replace(/[\s_-]+/g, '')
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const s = step1.items;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (!isSep(d.cp)) try out.appendSlice(arena, s[i .. i + d.len]);
        i += d.len;
    }
    return fu.str(out.items);
}

fn pascal(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    // replace(/[\s_-]+(.)/g, (_, c) => c.toUpperCase())
    var out: std.ArrayList(u8) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        const d = js.decodeAt(value, i);
        if (!isSep(d.cp)) {
            try out.appendSlice(arena, value[i .. i + d.len]);
            i += d.len;
            continue;
        }
        // Greedy run of separators, then backtrack until `.` has something to match.
        starts.clearRetainingCapacity();
        var j = i;
        while (j < value.len) {
            const e = js.decodeAt(value, j);
            if (!isSep(e.cp)) break;
            try starts.append(arena, j);
            j += e.len;
        }
        // Candidates for `.`: after the whole run, then each run character from the
        // last back to the second (the run keeps at least one character).
        var matched = false;
        var dot_at: usize = j;
        var k: usize = starts.items.len;
        while (true) {
            if (dot_at < value.len) {
                const e = js.decodeAt(value, dot_at);
                if (!isLineTerminator(e.cp)) {
                    try appendUpperDecoded(arena, &out, e, value[dot_at .. dot_at + e.len]);
                    i = dot_at + e.len;
                    matched = true;
                    break;
                }
            }
            if (k <= 1) break;
            k -= 1;
            dot_at = starts.items[k];
        }
        if (!matched) {
            try out.appendSlice(arena, value[i..j]);
            i = j;
        }
    }
    // replace(/^(.)/, c => c.toUpperCase())
    const s = out.items;
    if (s.len > 0) {
        const d = js.decodeAt(s, 0);
        if (!isLineTerminator(d.cp)) {
            var fin: std.ArrayList(u8) = .empty;
            try appendUpperDecoded(arena, &fin, d, s[0..d.len]);
            try fin.appendSlice(arena, s[d.len..]);
            return fu.str(fin.items);
        }
    }
    return fu.str(s);
}

fn snakeKebab(arena: Allocator, s: []const u8, sep: u8, extra: u8) Allocator.Error![]const u8 {
    // replace(/([a-z])([A-Z])/g, '$1<sep>$2')
    var a: std.ArrayList(u8) = .empty;
    try a.ensureTotalCapacity(arena, s.len + 4);
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and std.ascii.isLower(s[i]) and std.ascii.isUpper(s[i + 1])) {
            try a.appendSlice(arena, &.{ s[i], sep, s[i + 1] });
            i += 2;
        } else {
            try a.append(arena, s[i]);
            i += 1;
        }
    }
    // replace(/[\s<extra>]+/g, '<sep>')
    var b: std.ArrayList(u8) = .empty;
    const t = a.items;
    i = 0;
    var in_run = false;
    while (i < t.len) {
        const d = js.decodeAt(t, i);
        if (js.isJsSpace(d.cp) or d.cp == extra) {
            if (!in_run) try b.append(arena, sep);
            in_run = true;
        } else {
            in_run = false;
            try b.appendSlice(arena, t[i .. i + d.len]);
        }
        i += d.len;
    }
    return uc.lower(arena, b.items);
}

fn kebab(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return fu.str(try snakeKebab(ctx.arena, value, '-', '_'));
}

fn snake(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return fu.str(try snakeKebab(ctx.arena, value, '_', '-'));
}

fn uncamel(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    // replace(/([a-z0-9])([A-Z])/g, '$1 $2')
    var a: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (i + 1 < value.len and (std.ascii.isLower(value[i]) or std.ascii.isDigit(value[i])) and std.ascii.isUpper(value[i + 1])) {
            try a.appendSlice(arena, &.{ value[i], ' ', value[i + 1] });
            i += 2;
        } else {
            try a.append(arena, value[i]);
            i += 1;
        }
    }
    // replace(/([A-Z])([A-Z][a-z])/g, '$1 $2')
    const s = a.items;
    var b: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < s.len) {
        if (i + 2 < s.len and std.ascii.isUpper(s[i]) and std.ascii.isUpper(s[i + 1]) and std.ascii.isLower(s[i + 2])) {
            try b.appendSlice(arena, &.{ s[i], ' ', s[i + 1], s[i + 2] });
            i += 3;
        } else {
            try b.append(arena, s[i]);
            i += 1;
        }
    }
    return fu.str(try uc.lower(arena, b.items));
}

fn trim(_: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return fu.str(js.trim(value));
}

fn unescape(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    const a = try replaceAllLiteral(ctx.arena, value, "\\\"", "\"");
    return fu.str(try replaceAllLiteral(ctx.arena, a, "\\n", "\n"));
}

// ---------------------------------------------------------------------------
// truncate / truncatewords
// ---------------------------------------------------------------------------

fn inR(cp: u21, lo: u21, hi: u21) bool {
    return cp >= lo and cp <= hi;
}

/// Grapheme_Extend / SpacingMark approximation (common combining marks, variation
/// selectors, emoji modifiers, tags).
fn isExtend(cp: u21) bool {
    if (cp < 0x300) return false;
    return inR(cp, 0x300, 0x36F) or inR(cp, 0x483, 0x489) or inR(cp, 0x591, 0x5BD) or cp == 0x5BF or
        inR(cp, 0x5C1, 0x5C2) or inR(cp, 0x5C4, 0x5C5) or cp == 0x5C7 or inR(cp, 0x610, 0x61A) or
        inR(cp, 0x64B, 0x65F) or cp == 0x670 or inR(cp, 0x6D6, 0x6DC) or inR(cp, 0x6DF, 0x6E4) or
        inR(cp, 0x6E7, 0x6E8) or inR(cp, 0x6EA, 0x6ED) or inR(cp, 0x900, 0x903) or inR(cp, 0x93A, 0x93C) or
        inR(cp, 0x93E, 0x94F) or inR(cp, 0x951, 0x957) or inR(cp, 0x962, 0x963) or cp == 0xE31 or
        inR(cp, 0xE34, 0xE3A) or inR(cp, 0xE47, 0xE4E) or inR(cp, 0x1AB0, 0x1AFF) or inR(cp, 0x1DC0, 0x1DFF) or
        cp == 0x200C or inR(cp, 0x20D0, 0x20FF) or inR(cp, 0x302A, 0x302F) or inR(cp, 0x3099, 0x309A) or
        inR(cp, 0xFE00, 0xFE0F) or inR(cp, 0xFE20, 0xFE2F) or inR(cp, 0x1F3FB, 0x1F3FF) or
        inR(cp, 0xE0020, 0xE007F) or inR(cp, 0xE0100, 0xE01EF);
}

fn isPictographic(cp: u21) bool {
    return cp == 0xA9 or cp == 0xAE or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139 or
        inR(cp, 0x2194, 0x21AA) or inR(cp, 0x231A, 0x23FF) or cp == 0x24C2 or inR(cp, 0x25AA, 0x25FE) or
        inR(cp, 0x2600, 0x27BF) or inR(cp, 0x2934, 0x2935) or inR(cp, 0x2B05, 0x2B55) or cp == 0x3030 or
        cp == 0x303D or cp == 0x3297 or cp == 0x3299 or inR(cp, 0x1F000, 0x1FAFF);
}

const Hangul = enum { none, l, v, t, lv, lvt };

fn hangulType(cp: u21) Hangul {
    if (inR(cp, 0x1100, 0x115F) or inR(cp, 0xA960, 0xA97C)) return .l;
    if (inR(cp, 0x1160, 0x11A7) or inR(cp, 0xD7B0, 0xD7C6)) return .v;
    if (inR(cp, 0x11A8, 0x11FF) or inR(cp, 0xD7CB, 0xD7FB)) return .t;
    if (inR(cp, 0xAC00, 0xD7A3)) return if ((cp - 0xAC00) % 28 == 0) .lv else .lvt;
    return .none;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or inR(cp, 0x7F, 0x9F) or cp == 0x2028 or cp == 0x2029;
}

/// Start offsets of the grapheme clusters of `s` (an approximation of UAX #29
/// extended grapheme clusters), followed by `s.len`.
fn graphemeStarts(arena: Allocator, s: []const u8) Allocator.Error![]usize {
    var starts: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    var prev: u21 = 0;
    var cluster_pict = false;
    var ri_count: u32 = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        const cp = d.cp;
        var join = false;
        if (starts.items.len > 0) {
            if (prev == '\r' and cp == '\n') {
                join = true;
            } else if (isControl(prev) or isControl(cp)) {
                join = false;
            } else if (isExtend(cp) or cp == 0x200D) {
                join = true;
            } else if (prev == 0x200D and cluster_pict and isPictographic(cp)) {
                join = true;
            } else if (inR(cp, 0x1F1E6, 0x1F1FF) and inR(prev, 0x1F1E6, 0x1F1FF) and ri_count == 1) {
                join = true;
            } else {
                const hp = hangulType(prev);
                const hc = hangulType(cp);
                join = switch (hp) {
                    .l => hc == .l or hc == .v or hc == .lv or hc == .lvt,
                    .lv, .v => hc == .v or hc == .t,
                    .lvt, .t => hc == .t,
                    .none => false,
                };
            }
        }
        if (!join) {
            try starts.append(arena, i);
            cluster_pict = isPictographic(cp);
            ri_count = if (inR(cp, 0x1F1E6, 0x1F1FF)) 1 else 0;
        } else {
            if (inR(cp, 0x1F1E6, 0x1F1FF)) ri_count += 1;
            if (isPictographic(cp)) cluster_pict = true;
        }
        prev = cp;
        i += d.len;
    }
    try starts.append(arena, s.len);
    return starts.items;
}

const TruncateOptions = struct { limit: f64, suffix: []const u8 };

fn paramParts(arena: Allocator, param: ?[]const u8) Allocator.Error![]const []const u8 {
    const p = param orelse return &.{};
    if (p.len == 0) return &.{};
    const parts = try pu.splitParams(arena, pu.unwrapParamList(p));
    const out = try arena.alloc([]const u8, parts.len);
    for (parts, 0..) |part, i| out[i] = try pu.cleanParamToken(arena, part);
    return out;
}

fn parseTruncateParams(arena: Allocator, param: ?[]const u8) Allocator.Error!TruncateOptions {
    const parts = try paramParts(arena, param);
    const limit_text: []const u8 = if (parts.len > 0) parts[0] else "0";
    return .{
        .limit = jsops.parseInt10(limit_text) orelse std.math.nan(f64),
        .suffix = if (parts.len > 1) parts[1] else "…",
    };
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn validateLimitParams(arena: Allocator, param: ?[]const u8, example: []const u8) Allocator.Error!Validation {
    const parts = try paramParts(arena, param);
    if (parts.len == 0 or parts[0].len == 0) {
        return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "requires a non-negative limit (e.g., {s})", .{example}) };
    }
    if (parts.len > 2) return .{ .valid = false, .err = "accepts at most a limit and suffix" };
    if (!isAllDigits(parts[0])) return .{ .valid = false, .err = "limit must be a non-negative integer" };
    return .{};
}

fn validateTruncateParams(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    return validateLimitParams(arena, param, "truncate:100");
}

fn validateTruncatewordsParams(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    return validateLimitParams(arena, param, "truncatewords:20");
}

fn truncateString(ctx: *Ctx, s: []const u8, o: TruncateOptions) Err![]const u8 {
    const arena = ctx.arena;
    if (o.limit == 0) return "";
    const starts = try graphemeStarts(arena, s);
    const count: f64 = @floatFromInt(starts.len - 1);
    if (count <= o.limit) return s;
    const suffix_starts = try graphemeStarts(arena, o.suffix);
    const suffix_n = sliceEnd(suffix_starts.len - 1, o.limit);
    const suffix_bytes = o.suffix[0..suffix_starts[suffix_n]];
    const content_limit = @max(0, o.limit - @as(f64, @floatFromInt(suffix_n)));
    const content_n = sliceEnd(starts.len - 1, content_limit);
    return std.mem.concat(arena, u8, &.{ s[0..starts[content_n]], suffix_bytes });
}

fn truncateWordsString(ctx: *Ctx, s: []const u8, o: TruncateOptions) Err![]const u8 {
    if (o.limit == 0) return "";
    // words = matches of /\S+/g
    var count: usize = 0;
    var i: usize = 0;
    var final_end: ?usize = null;
    var target: ?usize = null; // index of the word at limit - 1
    if (!std.math.isNan(o.limit) and o.limit >= 1 and o.limit < 1e15) target = @intFromFloat(o.limit - 1);
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (js.isJsSpace(d.cp)) {
            i += d.len;
            continue;
        }
        var j = i;
        while (j < s.len) {
            const e = js.decodeAt(s, j);
            if (js.isJsSpace(e.cp)) break;
            j += e.len;
        }
        if (target != null and count == target.?) final_end = j;
        count += 1;
        i = j;
    }
    if (@as(f64, @floatFromInt(count)) <= o.limit) return s;
    const end = final_end orelse return ctx.fail("Cannot read properties of undefined (reading 'index')");
    return std.mem.concat(ctx.arena, u8, &.{ s[0..end], o.suffix });
}

/// Apply `f(ctx, string, opts)` to every string value (not keys), recursing.
fn mapStrings(ctx: *Ctx, v: Value, opts: TruncateOptions, comptime f: anytype) Err!Value {
    switch (v) {
        .string => |s| return .{ .string = try f(ctx, s, opts) },
        .array => |items| {
            const out = try ctx.arena.alloc(Value, items.len);
            for (items, 0..) |item, i| out[i] = try mapStrings(ctx, item, opts, f);
            return .{ .array = out };
        },
        .object => |o| {
            const n = try Object.create(ctx.arena);
            for (o.keys.items, o.vals.items) |k, val| try n.set(ctx.arena, k, try mapStrings(ctx, val, opts, f));
            return .{ .object = n };
        },
        else => return v,
    }
}

fn truncate(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const opts = try parseTruncateParams(ctx.arena, param);
    return mapStrings(ctx, try fu.inputValue(ctx, value, false), opts, truncateString);
}

fn truncatewords(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const opts = try parseTruncateParams(ctx.arena, param);
    return mapStrings(ctx, try fu.inputValue(ctx, value, false), opts, truncateWordsString);
}

// ---------------------------------------------------------------------------
// decode_uri / encode_uri
// ---------------------------------------------------------------------------

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// The byte encoded by `%XX` at `s[i..]`, if there is one.
fn pctByte(s: []const u8, i: usize) ?u8 {
    if (i + 3 > s.len or s[i] != '%') return null;
    const hi = hexVal(s[i + 1]) orelse return null;
    const lo = hexVal(s[i + 2]) orelse return null;
    return hi * 16 + lo;
}

/// `decodeURIComponent`, or null on a URIError.
fn decodeUriComponent(arena: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '%') {
            try out.append(arena, s[i]);
            i += 1;
            continue;
        }
        const b = pctByte(s, i) orelse return null;
        if (b < 0x80) {
            try out.append(arena, b);
            i += 3;
            continue;
        }
        const n: usize = if (b >= 0xC2 and b <= 0xDF) 2 else if (b >= 0xE0 and b <= 0xEF) 3 else if (b >= 0xF0 and b <= 0xF4) 4 else return null;
        var buf: [4]u8 = undefined;
        buf[0] = b;
        var k: usize = 1;
        while (k < n) : (k += 1) {
            const cb = pctByte(s, i + 3 * k) orelse return null;
            if (cb & 0xC0 != 0x80) return null;
            buf[k] = cb;
        }
        _ = std.unicode.utf8Decode(buf[0..n]) catch return null;
        try out.appendSlice(arena, buf[0..n]);
        i += 3 * n;
    }
    return out.items;
}

fn decodeValue(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return (try decodeUriComponent(arena, s)) orelse s;
}

fn isUriUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '-', '_', '.', '!', '~', '*', '\'', '(', ')' => true,
        else => false,
    };
}

fn encodeValue(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (s, 0..) |c, i| {
        // A lone surrogate (WTF-8 ED A0..BF xx) makes encodeURIComponent throw.
        if (c == 0xED and i + 1 < s.len and s[i + 1] >= 0xA0) return s;
        if (isUriUnreserved(c)) {
            try out.append(arena, c);
        } else {
            try out.appendSlice(arena, &.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
    return out.items;
}

fn decode_uri(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return mapKeysAndStrings2(ctx.arena, try fu.inputValue(ctx, value, false), decodeValue);
}

fn encode_uri(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    return mapKeysAndStrings2(ctx.arena, try fu.inputValue(ctx, value, false), encodeValue);
}

/// mapStringValues: strings only (object keys are kept).
fn mapKeysAndStrings2(arena: Allocator, v: Value, comptime f: fn (Allocator, []const u8) Allocator.Error![]const u8) Allocator.Error!Value {
    return fu.mapStringValues(arena, v, f);
}

// ---------------------------------------------------------------------------
// safe_name
// ---------------------------------------------------------------------------

fn validateSafeNameParams(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{};
    if (p.len == 0) return .{};
    const os_raw = try pu.cleanScalarParam(arena, p);
    const os: ?[]const u8 = if (os_raw) |o| try uc.lower(arena, o) else null;
    const valid = if (os) |o| (std.mem.eql(u8, o, "windows") or std.mem.eql(u8, o, "mac") or std.mem.eql(u8, o, "linux")) else false;
    if (!valid) {
        return .{ .valid = false, .err = try std.fmt.allocPrint(arena, "invalid OS \"{s}\". Use \"windows\", \"mac\", or \"linux\"", .{os orelse ""}) };
    }
    return .{};
}

const RemoveSet = enum { obsidian, windows, mac, linux };

fn removed(set: RemoveSet, cp: u21) bool {
    return switch (set) {
        .obsidian => cp == '#' or cp == '|' or cp == '^' or cp == '[' or cp == ']',
        .windows => cp < 0x20 or switch (cp) {
            '<', '>', ':', '"', '/', '\\', '|', '?', '*' => true,
            else => false,
        },
        .mac => cp < 0x20 or cp == '/' or cp == ':',
        .linux => cp < 0x20 or cp == '/',
    };
}

fn removeChars(arena: Allocator, s: []const u8, set: RemoveSet) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (!removed(set, d.cp)) out.appendSliceAssumeCapacity(s[i .. i + d.len]);
        i += d.len;
    }
    return out.items;
}

/// /^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$/i
fn isReservedName(s: []const u8) bool {
    const names = [_][]const u8{ "con", "prn", "aux", "nul" };
    var rest: ?[]const u8 = null;
    for (names) |n| {
        if (s.len >= n.len and std.ascii.eqlIgnoreCase(s[0..n.len], n)) rest = s[n.len..];
    }
    if (rest == null and s.len >= 4 and std.ascii.isDigit(s[3])) {
        if (std.ascii.eqlIgnoreCase(s[0..3], "com") or std.ascii.eqlIgnoreCase(s[0..3], "lpt")) rest = s[4..];
    }
    const r = rest orelse return false;
    if (r.len == 0) return true;
    if (r[0] != '.') return false;
    var i: usize = 1;
    while (i < r.len) {
        const d = js.decodeAt(r, i);
        if (isLineTerminator(d.cp)) return false;
        i += d.len;
    }
    return true;
}

/// Removal of /[\s.]+$/
fn stripTrailingSpaceDots(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        if (s[end - 1] == '.') {
            end -= 1;
            continue;
        }
        var st = end - 1;
        while (st > 0 and s[st] & 0xC0 == 0x80 and end - st < 4) st -= 1;
        const d = js.decodeAt(s, st);
        if (st + d.len != end or !js.isJsSpace(d.cp)) break;
        end = st;
    }
    return s[0..end];
}

fn safe_name(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const os_raw = try pu.cleanScalarParam(arena, param);
    const os: []const u8 = if (os_raw) |o| try uc.lower(arena, o) else "default";

    var s = try removeChars(arena, value, .obsidian);
    const is_windows = std.mem.eql(u8, os, "windows");
    const is_mac = std.mem.eql(u8, os, "mac");
    const is_linux = std.mem.eql(u8, os, "linux");
    if (is_mac or is_linux) {
        s = try removeChars(arena, s, if (is_mac) .mac else .linux);
        if (s.len > 0 and s[0] == '.') s = try std.mem.concat(arena, u8, &.{ "_", s[1..] });
    } else {
        // Windows rules; the default is the combination of all rules.
        s = try removeChars(arena, s, .windows);
        if (isReservedName(s)) s = try std.mem.concat(arena, u8, &.{ "_", s });
        s = stripTrailingSpaceDots(s);
        if (!is_windows and s.len > 0 and s[0] == '.') s = try std.mem.concat(arena, u8, &.{ "_", s[1..] });
    }
    // Remove leading periods; leave room for ' 1.md'.
    var lead: usize = 0;
    while (lead < s.len and s[lead] == '.') lead += 1;
    s = fu.substrCodePoints(s[lead..], 0, 245);
    if (s.len == 0) s = "Untitled";
    return fu.str(s);
}

// ---------------------------------------------------------------------------
// strip_md
// ---------------------------------------------------------------------------

// JavaScript regex pieces expressed for PCRE (ASCII \w, JS \s and line terminators).
const DOT = "[^\\n\\r\\x{2028}\\x{2029}]";
const WS = "[\\t\\n\\x0B\\x0C\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}]";
const NWS = "[^\\t\\n\\x0B\\x0C\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}]";
const WORD = "[A-Za-z0-9_]";
/// `^` and `$` of a JavaScript multiline regex.
const LB = "(?<![^\\n\\r\\x{2028}\\x{2029}])";
const LE = "(?![^\\n\\r\\x{2028}\\x{2029}])";

const Repl = union(enum) { lit: []const u8, group: u32, wiki };
const Rule = struct { pat: []const u8, repl: Repl };

const strip_rules = [_]Rule{
    .{ .pat = "!\\[([^\\]]*)\\]\\([^)]+\\)", .repl = .{ .lit = "" } },
    .{ .pat = "!\\[\\[([^\\]]+)\\]\\]", .repl = .{ .lit = "" } },
    .{ .pat = "\\[([^\\]]+)\\]\\([^)]+\\)", .repl = .{ .group = 1 } },
    .{ .pat = "https?://" ++ NWS ++ "+", .repl = .{ .lit = "" } },
    .{ .pat = "(\\*\\*|__)(" ++ DOT ++ "*?)\\1", .repl = .{ .group = 2 } },
    .{ .pat = "(\\*|_)(" ++ DOT ++ "*?)\\1", .repl = .{ .group = 2 } },
    .{ .pat = "==(" ++ DOT ++ "*?)==", .repl = .{ .group = 1 } },
    .{ .pat = LB ++ "#+" ++ WS ++ "+", .repl = .{ .lit = "" } },
    .{ .pat = "`([^`]+)`", .repl = .{ .group = 1 } },
    .{ .pat = "```(?s:.*?)```", .repl = .{ .lit = "" } },
    .{ .pat = "~~(" ++ DOT ++ "*?)~~", .repl = .{ .group = 1 } },
    .{ .pat = LB ++ "[-*+] (?:\\[[x ]\\] )?", .repl = .{ .lit = "" } },
    .{ .pat = LB ++ "[-*_]{3,}" ++ WS ++ "*" ++ LE, .repl = .{ .lit = "" } },
    .{ .pat = LB ++ ">" ++ WS ++ "+", .repl = .{ .lit = "" } },
    .{ .pat = "\\|" ++ DOT ++ "*\\|", .repl = .{ .lit = "" } },
    .{ .pat = "([~^])(" ++ WORD ++ "+)\\1", .repl = .{ .group = 2 } },
    .{ .pat = ":[a-z_]+:", .repl = .{ .lit = "" } },
    .{ .pat = "<[^>]+>", .repl = .{ .lit = "" } },
    .{ .pat = "\\[" ++ WS ++ "*\\]", .repl = .{ .lit = "" } },
    .{ .pat = "\\[\\^[^\\]]+\\]", .repl = .{ .lit = "" } },
    .{ .pat = LB ++ "\\*\\[[^\\]]+\\]:" ++ DOT ++ "+" ++ LE, .repl = .{ .lit = "" } },
    .{ .pat = "\\[\\[([^\\]|]+)\\|?([^\\]]*)\\]\\]", .repl = .wiki },
    .{ .pat = "\\n{3,}", .repl = .{ .lit = "\n\n" } },
};

/// Word a PCRE2 compile error like V8 does for the common mistakes, so the error
/// and warning texts match the reference; other messages are passed through.
fn jsRegexError(pcre: []const u8) []const u8 {
    const map = [_][2][]const u8{
        .{ "missing closing parenthesis", "Unterminated group" },
        .{ "unmatched closing parenthesis", "Unmatched ')'" },
        .{ "quantifier does not follow a repeatable item", "Nothing to repeat" },
        .{ "missing terminating ] for character class", "Unterminated character class" },
        .{ "range out of order in character class", "Range out of order in character class" },
    };
    for (map) |e| if (std.mem.eql(u8, pcre, e[0])) return e[1];
    return pcre;
}

/// Compile a JavaScript regular expression (see text_regex.zig); errors carry V8's wording.
fn compileJs(arena: Allocator, pattern: []const u8, flags: regex.Flags) Allocator.Error!regex.CompileResult {
    switch (try text_regex.translate(arena, pattern, flags)) {
        .err => |m| return .{ .err = m },
        .ok => |p| return switch (try regex.compile(arena, p, flags)) {
            .ok => |r| .{ .ok = r },
            .err => |m| .{ .err = jsRegexError(m) },
        },
    }
}

fn compileOrFail(ctx: *Ctx, pattern: []const u8, flags: regex.Flags) Err!regex.Regex {
    return switch (try regex.compile(ctx.arena, pattern, flags)) {
        .ok => |r| r,
        .err => |m| ctx.failFmt("Invalid regular expression: /{s}/: {s}", .{ pattern, jsRegexError(m) }),
    };
}

fn applyRule(ctx: *Ctx, s_in: []const u8, rule: Rule) Err![]const u8 {
    const s = regexSubject(s_in);
    const arena = ctx.arena;
    var re = try compileOrFail(ctx, rule.pat, .{});
    defer re.deinit();
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var last: usize = 0;
    while (pos <= s.len) {
        const m = re.exec(s, pos) orelse break;
        const st = m.start();
        const en = m.end();
        try out.appendSlice(arena, s[last..st]);
        switch (rule.repl) {
            .lit => |t| try out.appendSlice(arena, t),
            .group => |g| try out.appendSlice(arena, m.group(g) orelse ""),
            .wiki => {
                const p2 = m.group(2) orelse "";
                try out.appendSlice(arena, if (p2.len > 0) p2 else (m.group(1) orelse ""));
            },
        }
        last = en;
        if (en == st) {
            if (en >= s.len) break;
            pos = en + js.decodeAt(s, en).len;
        } else pos = en;
    }
    try out.appendSlice(arena, s[last..]);
    return out.items;
}

fn strip_md(ctx: *Ctx, value: []const u8, _: ?[]const u8) Err!Value {
    var s = value;
    inline for (strip_rules) |rule| s = try applyRule(ctx, s, rule);
    return fu.str(js.trim(s));
}

// ---------------------------------------------------------------------------
// replace
// ---------------------------------------------------------------------------

const Pair = struct { []const u8, []const u8 };

/// Split at the first top-level `:` (outside quotes, or a leading `/regex/`).
fn splitReplacementPair(value: []const u8) ?Pair {
    var quote: u8 = 0;
    var in_regex = false;
    var escaped = false;
    for (value, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (in_regex) {
            if (c == '/') in_regex = false;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '/' and js.trim(value[0..i]).len == 0) {
            in_regex = true;
        } else if (c == ':') {
            return .{ value[0..i], value[i + 1 ..] };
        }
    }
    return null;
}

/// The legacy pair split: first `:` preceded by `[^\\]["']` and followed by a quote.
fn splitLegacyPair(value: []const u8) ?Pair {
    var i: usize = 2;
    while (i + 1 < value.len) : (i += 1) {
        if (value[i] != ':') continue;
        const q = value[i - 1];
        if ((q == '"' or q == '\'') and value[i - 2] != '\\' and (value[i + 1] == '"' or value[i + 1] == '\'')) {
            return .{ value[0..i], value[i + 1 ..] };
        }
    }
    return null;
}

/// /^(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')$/
fn isQuotedLiteral(s: []const u8) bool {
    if (s.len < 2) return false;
    const q = s[0];
    if (q != '"' and q != '\'') return false;
    var i: usize = 1;
    while (i < s.len) {
        const c = s[i];
        if (c == q) return i == s.len - 1;
        if (c == '\\') {
            if (i + 1 >= s.len) return false;
            const d = js.decodeAt(s, i + 1);
            if (isLineTerminator(d.cp)) return false;
            i += 1 + d.len;
        } else i += 1;
    }
    return false;
}

fn isRegexFlag(c: u8) bool {
    return switch (c) {
        'g', 'i', 'm', 's', 'u', 'y' => true,
        else => false,
    };
}

/// /^\/(?:\\.|[^/\\])+\/[gimsuy]*$/
fn isRegexLiteral(s: []const u8) bool {
    if (s.len < 3 or s[0] != '/') return false;
    var i: usize = 1;
    var count: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '/') break;
        if (c == '\\') {
            if (i + 1 >= s.len) return false;
            const d = js.decodeAt(s, i + 1);
            if (isLineTerminator(d.cp)) return false;
            i += 1 + d.len;
        } else i += 1;
        count += 1;
    }
    if (i >= s.len or count == 0) return false;
    for (s[i + 1 ..]) |c| if (!isRegexFlag(c)) return false;
    return true;
}

fn skipSpace(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (!js.isJsSpace(d.cp)) break;
        i += d.len;
    }
    return i;
}

/// /["'][^"']*["']\s*:/
fn legacyQuotedColon(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '"' and s[i] != '\'') continue;
        var j = i + 1;
        while (j < s.len and s[j] != '"' and s[j] != '\'') j += 1;
        if (j >= s.len) return false;
        const k = skipSpace(s, j + 1);
        if (k < s.len and s[k] == ':') return true;
    }
    return false;
}

/// /\/[^/]+\/[gimsuy]*\s*:/
fn legacyRegexColon(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '/') continue;
        const j = std.mem.indexOfScalarPos(u8, s, i + 1, '/') orelse return false;
        if (j == i + 1) continue;
        var k = j + 1;
        while (k < s.len and isRegexFlag(s[k])) k += 1;
        k = skipSpace(s, k);
        if (k < s.len and s[k] == ':') return true;
    }
    return false;
}

fn validateReplaceParams(arena: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    const p = param orelse return .{ .valid = false, .err = "requires search and replacement (e.g., replace:\"old\":\"new\")" };
    if (p.len == 0) return .{ .valid = false, .err = "requires search and replacement (e.g., replace:\"old\":\"new\")" };
    const unwrapped = pu.unwrapParamList(p);
    const replacements = try pu.splitParams(arena, unwrapped);
    var all_valid = replacements.len > 0;
    if (all_valid) {
        for (replacements) |r| {
            const pair = splitReplacementPair(r) orelse {
                all_valid = false;
                break;
            };
            const search = js.trim(pair[0]);
            const rv = js.trim(pair[1]);
            const quoted_search = isQuotedLiteral(search);
            const regex_search = isRegexLiteral(search);
            const quoted_repl = rv.len == 0 or isQuotedLiteral(rv);
            if (!((quoted_search or regex_search) and quoted_repl)) {
                all_valid = false;
                break;
            }
        }
    }
    const legacy_valid = legacyQuotedColon(unwrapped) or legacyRegexColon(unwrapped);
    if (!all_valid and !legacy_valid) {
        return .{ .valid = false, .err = "values must be quoted (e.g., replace:\"old\":\"new\" or replace:\"text\":\"\")" };
    }
    return .{};
}

/// `\\([nrt]|[^nrt])` → the control character, or the escaped character itself.
fn processEscapedCharacters(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const d = js.decodeAt(s, i + 1);
            switch (s[i + 1]) {
                'n' => try out.append(arena, '\n'),
                'r' => try out.append(arena, '\r'),
                't' => try out.append(arena, '\t'),
                else => try out.appendSlice(arena, s[i + 1 .. i + 1 + d.len]),
            }
            i += 1 + d.len;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn clampLen(n: i64) usize {
    return if (n < 0) 0 else @intCast(n);
}

fn ilen(n: usize) i64 {
    return @intCast(n);
}

extern fn pcre2_pattern_info_8(code: *anyopaque, what: u32, where: *anyopaque) c_int;

const NamedGroup = struct { name: []const u8, index: u32 };

/// Name → group number pairs (local copy: `Regex.namedGroups` does not compile).
fn namedGroupsOf(arena: Allocator, re: *const regex.Regex) Allocator.Error![]const NamedGroup {
    var count: u32 = 0;
    var entry_size: u32 = 0;
    var table: [*]const u8 = undefined;
    _ = pcre2_pattern_info_8(re.code, 17, &count);
    if (count == 0) return &.{};
    _ = pcre2_pattern_info_8(re.code, 18, &entry_size);
    _ = pcre2_pattern_info_8(re.code, 19, @ptrCast(&table));
    const out = try arena.alloc(NamedGroup, count);
    for (out, 0..) |*p, i| {
        const e = table + i * entry_size;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(e + 2)));
        p.* = .{ .name = try arena.dupe(u8, name), .index = (@as(u32, e[0]) << 8) | e[1] };
    }
    return out;
}

/// `String.prototype.replace` with native `$` expansion, checking the output length
/// at every expansion (port of `boundedReplace`).
fn boundedReplace(ctx: *Ctx, input_in: []const u8, re: *regex.Regex, replacement: []const u8) Err![]const u8 {
    const input = regexSubject(input_in);
    const arena = ctx.arena;
    const named = try namedGroupsOf(arena, re);
    const global = re.flags.global;
    var out: std.ArrayList(u8) = .empty;
    var length: i64 = ilen(input.len);
    var pos: usize = 0;
    var last: usize = 0;
    while (pos <= input.len) {
        const m = re.exec(input, pos) orelse break;
        const st = m.start();
        const en = m.end();
        try out.appendSlice(arena, input[last..st]);
        const match_len: i64 = ilen(en - st);
        var expanded_len: i64 = ilen(replacement.len);
        const exp_start = out.items.len;
        var i: usize = 0;
        while (i < replacement.len) {
            if (replacement[i] != '$' or i + 1 >= replacement.len) {
                try out.append(arena, replacement[i]);
                i += 1;
                continue;
            }
            const k = replacement[i + 1];
            var token_len: usize = 0;
            var sub: ?[]const u8 = null; // null: keep the token text
            var sub_extra: ?u8 = null;
            switch (k) {
                '$' => {
                    token_len = 2;
                    sub = "$";
                },
                '&' => {
                    token_len = 2;
                    sub = input[st..en];
                },
                '`' => {
                    token_len = 2;
                    sub = input[0..st];
                },
                '\'' => {
                    token_len = 2;
                    sub = input[en..];
                },
                '0'...'9' => {
                    const two = i + 2 < replacement.len and std.ascii.isDigit(replacement[i + 2]);
                    token_len = if (two) 3 else 2;
                    const d1: u32 = k - '0';
                    const idx: u32 = if (two) d1 * 10 + (replacement[i + 2] - '0') else d1;
                    if (idx > 0 and idx <= m.groups) {
                        sub = m.group(idx) orelse "";
                    } else if (two and d1 > 0 and d1 <= m.groups) {
                        sub = m.group(d1) orelse "";
                        sub_extra = replacement[i + 2];
                    }
                },
                '<' => {
                    if (std.mem.indexOfScalarPos(u8, replacement, i + 2, '>')) |j| {
                        token_len = j - i + 1;
                        if (named.len > 0) {
                            const name = replacement[i + 2 .. j];
                            sub = "";
                            for (named) |ng| if (std.mem.eql(u8, ng.name, name)) {
                                sub = m.group(ng.index) orelse "";
                                break;
                            };
                        }
                    }
                },
                else => {},
            }
            if (token_len == 0) {
                try out.append(arena, '$');
                i += 1;
                continue;
            }
            const token = replacement[i .. i + token_len];
            var sub_len: usize = token.len;
            if (sub) |sv| {
                try out.appendSlice(arena, sv);
                sub_len = sv.len;
                if (sub_extra) |e| {
                    try out.append(arena, e);
                    sub_len += 1;
                }
            } else try out.appendSlice(arena, token);
            expanded_len += ilen(sub_len) - ilen(token.len);
            try ctx.checkLength(clampLen(length - match_len + expanded_len));
            i += token_len;
        }
        length += ilen(out.items.len - exp_start) - match_len;
        try ctx.checkLength(clampLen(length));
        last = en;
        if (!global) break;
        if (en == st) {
            if (en >= input.len) break;
            pos = en + js.decodeAt(input, en).len;
        } else pos = en;
    }
    try out.appendSlice(arena, input[last..]);
    return out.items;
}

fn hasDuplicateFlags(flags: []const u8) bool {
    for (flags, 0..) |c, i| {
        if (std.mem.indexOfScalar(u8, flags[0..i], c) != null) return true;
    }
    return false;
}

/// Literal `split(search)` + `join(replace)` with the length check of the reference.
fn literalSplitJoin(ctx: *Ctx, acc: []const u8, search: []const u8, repl: []const u8) Err![]const u8 {
    var count: i64 = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, acc, i, search)) |at| {
        count += 1;
        i = at + search.len;
    }
    const projected: i64 = ilen(acc.len) + count * (ilen(repl.len) - ilen(search.len));
    try ctx.checkLength(clampLen(projected));
    return replaceAllLiteral(ctx.arena, acc, search, repl);
}

fn applyReplacement(ctx: *Ctx, acc: []const u8, replacement: []const u8) Err![]const u8 {
    const arena = ctx.arena;
    const pair = splitReplacementPair(replacement) orelse splitLegacyPair(replacement) orelse return acc;
    var search = pu.unquoteParamToken(pair[0]);
    var repl = pu.unquoteParamToken(pair[1]);

    if (pu.parseRegexPattern(search)) |ri| {
        if (!ctx.allow_regex) return ctx.raise(.INVALID_FILTER_ARGUMENTS, "Regex replacements are disabled");
        repl = try processEscapedCharacters(arena, repl);
        if (hasDuplicateFlags(ri.flags)) {
            try ctx.warnCode(.INVALID_FILTER_INPUT, try std.fmt.allocPrint(arena, "Invalid regular expression: Invalid flags supplied to RegExp constructor '{s}'", .{ri.flags}));
            return acc;
        }
        const rflags = regex.Flags.parse(ri.flags);
        var re = switch (try compileJs(arena, ri.pattern, rflags)) {
            .ok => |r| r,
            .err => |m| {
                try ctx.warnCode(.INVALID_FILTER_INPUT, try std.fmt.allocPrint(arena, "Invalid regular expression: Invalid regular expression: /{s}/{s}: {s}", .{ ri.pattern, ri.flags, m }));
                return acc;
            },
        };
        defer re.deinit();
        return boundedReplace(ctx, acc, &re, repl);
    }

    search = try processEscapedCharacters(arena, search);
    repl = try processEscapedCharacters(arena, repl);

    if (std.mem.eql(u8, search, "|") or std.mem.eql(u8, search, ":") or
        std.mem.indexOfAny(u8, search, "\n\r\t") != null)
    {
        return literalSplitJoin(ctx, acc, search, repl);
    }

    const pattern = try regex.escape(arena, search);
    var re = try compileOrFail(ctx, pattern, .{ .global = true });
    defer re.deinit();
    return boundedReplace(ctx, acc, &re, repl);
}

fn replace(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const p = param orelse return fu.str(value);
    if (p.len == 0) return fu.str(value);
    const replacements = try pu.splitParams(ctx.arena, pu.unwrapParamList(p));
    var acc = value;
    for (replacements) |r| acc = try applyReplacement(ctx, acc, r);
    return fu.str(acc);
}

// ---------------------------------------------------------------------------
// split
// ---------------------------------------------------------------------------

fn splitChars(ctx: *Ctx, s: []const u8) Err!Value {
    var items: std.ArrayList(Value) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        try items.append(ctx.arena, .{ .string = s[i .. i + d.len] });
        i += d.len;
    }
    return .{ .array = items.items };
}

fn splitLiteral(ctx: *Ctx, s: []const u8, sep: []const u8) Err!Value {
    var items: std.ArrayList(Value) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, sep)) |at| {
        try items.append(ctx.arena, .{ .string = s[i..at] });
        i = at + sep.len;
    }
    try items.append(ctx.arena, .{ .string = s[i..] });
    return .{ .array = items.items };
}

/// `String.prototype.split(regex)` (captures are included, unmatched ones as null).
fn splitRegex(ctx: *Ctx, s_in: []const u8, re: *regex.Regex) Err!Value {
    const s = regexSubject(s_in);
    var items: std.ArrayList(Value) = .empty;
    const arena = ctx.arena;
    if (s.len == 0) {
        if (re.exec(s, 0) != null) return .{ .array = &.{} };
        try items.append(arena, .{ .string = s });
        return .{ .array = items.items };
    }
    var p: usize = 0;
    var q: usize = 0;
    while (q < s.len) {
        const m = re.exec(s, q) orelse break;
        const ms = m.start();
        if (ms >= s.len) break;
        const e = @min(m.end(), s.len);
        if (e == p) {
            q = ms + js.decodeAt(s, ms).len;
            continue;
        }
        try items.append(arena, .{ .string = s[p..ms] });
        var g: u32 = 1;
        while (g <= m.groups) : (g += 1) {
            try items.append(arena, if (m.group(g)) |t| Value{ .string = t } else .null);
        }
        p = e;
        q = p;
    }
    try items.append(arena, .{ .string = s[p..] });
    return .{ .array = items.items };
}

fn split(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const result: Value = blk: {
        const p0 = param orelse break :blk try splitChars(ctx, value);
        if (p0.len == 0) break :blk try splitChars(ctx, value);
        const sep = pu.unquoteScalarParam(p0) orelse "";
        if (sep.len == 0) break :blk try splitChars(ctx, value);
        if (fu.codePointLen(sep) == 1 or !ctx.allow_regex) break :blk try splitLiteral(ctx, value, sep);
        var re = switch (try compileJs(arena, sep, .{})) {
            .ok => |r| r,
            .err => |m| return ctx.failFmt("Invalid regular expression: /{s}/: {s}", .{ sep, m }),
        };
        defer re.deinit();
        break :blk try splitRegex(ctx, value, &re);
    };
    return fu.str(try fu.toJson(arena, result));
}

// ---------------------------------------------------------------------------
// template
// ---------------------------------------------------------------------------

fn validateTemplateParams(_: Allocator, param: ?[]const u8) Allocator.Error!Validation {
    if (param == null or param.?.len == 0) {
        return .{ .valid = false, .err = "requires a template string (e.g., template:\"${name}\")" };
    }
    return .{};
}

/// End offset of `"(?:\\.|[^"\\])*"` starting at the quote `s[p]`.
fn quotedEnd(s: []const u8, p: usize) ?usize {
    var i = p + 1;
    while (i < s.len) {
        const c = s[i];
        if (c == '"') return i + 1;
        if (c == '\\') {
            if (i + 1 >= s.len) return null;
            const d = js.decodeAt(s, i + 1);
            if (isLineTerminator(d.cp)) return null;
            i += 1 + d.len;
        } else i += 1;
    }
    return null;
}

/// Port of `parseObjectString`: `key: value` pairs found by
/// /(\w+):\s*("(?:\\.|[^"\\])*"|[^,}]+)/g
fn parseObjectString(arena: Allocator, s: []const u8) Allocator.Error!*Object {
    const obj = try Object.create(arena);
    var pos: usize = 0;
    while (pos < s.len) {
        var i = pos;
        while (i < s.len and !isWordByte(s[i])) i += 1;
        if (i >= s.len) break;
        var j = i;
        while (j < s.len and isWordByte(s[j])) j += 1;
        if (j >= s.len or s[j] != ':') {
            pos = j;
            continue;
        }
        const key = s[i..j];
        const after_colon = j + 1;
        var value: ?[]const u8 = null;
        var end: usize = 0;
        // The quoted alternative, then `[^,}]+`; \s* gives back characters if needed.
        var p = skipSpace(s, after_colon);
        while (true) {
            if (p < s.len and s[p] == '"') {
                if (quotedEnd(s, p)) |qe| {
                    value = s[p..qe];
                    end = qe;
                    break;
                }
            }
            var e = p;
            while (e < s.len and s[e] != ',' and s[e] != '}') e += 1;
            if (e > p) {
                value = s[p..e];
                end = e;
                break;
            }
            if (p <= after_colon) break;
            var st = p - 1;
            while (st > after_colon and s[st] & 0xC0 == 0x80) st -= 1;
            p = st;
        }
        const v = value orelse {
            pos = j;
            continue;
        };
        var vs = v;
        if (vs.len >= 1 and vs[0] == '"' and vs[vs.len - 1] == '"') {
            vs = if (vs.len >= 2) vs[1 .. vs.len - 1] else "";
        }
        try obj.set(arena, key, if (std.mem.eql(u8, vs, "undefined")) .undefined else .{ .string = vs });
        pos = end;
    }
    return obj;
}

fn replaceTemplateVariables(arena: Allocator, item: Value, tpl: []const u8) Allocator.Error![]const u8 {
    var obj = item;
    if (item == .string) {
        const o = try parseObjectString(arena, item.string);
        const cur = o.get("str");
        if (cur == null or cur.? == .undefined) try o.set(arena, "str", item);
        obj = .{ .object = o };
    }

    // template.replace(/\$\{([\w.]+)\}/g, ...)
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tpl.len) {
        if (tpl[i] == '$' and i + 1 < tpl.len and tpl[i + 1] == '{') {
            var j = i + 2;
            while (j < tpl.len and (isWordByte(tpl[j]) or tpl[j] == '.')) j += 1;
            if (j > i + 2 and j < tpl.len and tpl[j] == '}') {
                const prop = try fu.ownPropertyAtPath(arena, obj, tpl[i + 2 .. j]);
                const v = prop.value;
                const skip = v == .undefined or (v == .string and std.mem.eql(u8, v.string, "undefined"));
                if (!skip) try out.appendSlice(arena, try jsops.toString(arena, v));
                i = j + 1;
                continue;
            }
        }
        try out.append(arena, tpl[i]);
        i += 1;
    }
    const replaced = try replaceAllLiteral(arena, out.items, "\\n", "\n");

    // Drop blank lines.
    var result: std.ArrayList(u8) = .empty;
    var first = true;
    var lines = std.mem.splitScalar(u8, replaced, '\n');
    while (lines.next()) |line| {
        if (js.trim(line).len == 0) continue;
        if (!first) try result.append(arena, '\n');
        first = false;
        try result.appendSlice(arena, line);
    }
    return js.trim(result.items);
}

fn template(ctx: *Ctx, value: []const u8, param: ?[]const u8) Err!Value {
    const arena = ctx.arena;
    const p = param orelse return fu.str(value);
    if (p.len == 0) return fu.str(value);
    const tpl = pu.unquoteScalarParam(p) orelse "";

    const items: []const Value = blk: {
        if (try tryParseJson(arena, value)) |v| {
            if (v == .array) break :blk v.array;
            const one = try arena.alloc(Value, 1);
            one[0] = v;
            break :blk one;
        }
        const one = try arena.alloc(Value, 1);
        one[0] = .{ .string = value };
        break :blk one;
    };

    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, idx| {
        if (idx > 0) try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, try replaceTemplateVariables(arena, item, tpl));
    }
    return fu.str(out.items);
}

// ---------------------------------------------------------------------------
// Tests (ports of tests/filters/<name>.test.ts in the reference)
// ---------------------------------------------------------------------------

const testing = std.testing;
const Harness = @import("../filter_testing.zig").Harness;
const engine_mod = @import("../engine.zig");

test {
    _ = @import("../unicode_case.zig");
    _ = text_regex;
}

fn expectFilter(f: filter.FilterFn, input: []const u8, param: ?[]const u8, expected: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(f, input, param, expected);
}

const RenderOpts = struct { allow_regex: bool = true };

/// Render with the implemented filters; returns the output (errors fail the test unless `want_errors`).
fn renderTemplate(h: *Harness, template_src: []const u8, vars_json: []const u8, opts: RenderOpts) !engine_mod.Result {
    const a = h.arena();
    const reg = try a.create(filter.Registry);
    reg.* = .empty;
    try @import("../filters.zig").populate(a, reg);
    const eng: engine_mod.Engine = .{ .registry = reg, .allow_regex = opts.allow_regex };
    const vars = try json.parse(a, vars_json);
    return eng.render(a, template_src, .{ .variables = vars }, .{});
}

fn expectRender(template_src: []const u8, vars_json: []const u8, expected: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    const res = try renderTemplate(h, template_src, vars_json, .{});
    try testing.expectEqual(@as(usize, 0), res.errors.len);
    try testing.expectEqual(@as(usize, 0), res.warnings.len);
    try testing.expectEqualStrings(expected, res.output);
}

fn validateCodes(template_src: []const u8) !usize {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    const reg = try a.create(filter.Registry);
    reg.* = .empty;
    try @import("../filters.zig").populate(a, reg);
    const eng: engine_mod.Engine = .{ .registry = reg };
    const errs = try eng.validateTemplate(a, template_src);
    for (errs) |e| try testing.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, e.code);
    return errs.len;
}

test "upper" {
    try expectFilter(upper, "hello world", null, "HELLO WORLD");
    try expectFilter(upper, "Hello World", null, "HELLO WORLD");
    try expectFilter(upper, "HELLO", null, "HELLO");
    try expectFilter(upper, "", null, "");
    try expectFilter(upper, "hello123!", null, "HELLO123!");
    try expectFilter(upper, "héllo straße ωμέγα", null, "HÉLLO STRASSE ΩΜΈΓΑ");
}

test "lower" {
    try expectFilter(lower, "HELLO WORLD", null, "hello world");
    try expectFilter(lower, "Hello World", null, "hello world");
    try expectFilter(lower, "hello", null, "hello");
    try expectFilter(lower, "", null, "");
    try expectFilter(lower, "HELLO123!", null, "hello123!");
    try expectFilter(lower, "HÉLLO ΩΜΈΓΑ ПРИВЕТ", null, "héllo ωμέγα привет");
}

test "capitalize" {
    try expectFilter(capitalize, "hELLO wORLD", null, "Hello world");
    try expectFilter(capitalize, "Hello", null, "Hello");
    try expectFilter(capitalize, "hello", null, "Hello");
    try expectFilter(capitalize, "HELLO", null, "Hello");
    try expectFilter(capitalize, "", null, "");
    try expectFilter(capitalize, "h", null, "H");
    // JSON input is capitalized structurally, keys included.
    try expectFilter(capitalize, "{\"nAME\":[\"aDA\",1]}", null, "{\"Name\":[\"Ada\",1]}");
}

test "title" {
    try expectFilter(title, "hello world", null, "Hello World");
    try expectFilter(title, "Hello World", null, "Hello World");
    try expectFilter(title, "HELLO WORLD", null, "Hello World");
    try expectFilter(title, "hello", null, "Hello");
    try expectFilter(title, "", null, "");
    try expectFilter(title, "hello   world", null, "Hello World");
    try expectFilter(title, "the lord of the rings", null, "The Lord of the Rings");
    try expectFilter(title, "[\"war and peace\"]", null, "[\"War and Peace\"]");
}

test "camel" {
    try expectFilter(camel, "hello world", null, "helloWorld");
    try expectFilter(camel, "Hello World", null, "helloWorld");
    try expectFilter(camel, "hello-world", null, "helloWorld");
    // The current implementation strips underscores but doesn't capitalize.
    try expectFilter(camel, "hello_world", null, "helloworld");
    try expectFilter(camel, "hello", null, "hello");
    try expectFilter(camel, "", null, "");
    try expectFilter(camel, "hello   world", null, "helloWorld");
}

test "pascal" {
    try expectFilter(pascal, "hello world", null, "HelloWorld");
    try expectFilter(pascal, "hello-world", null, "HelloWorld");
    try expectFilter(pascal, "hello_world", null, "HelloWorld");
    try expectFilter(pascal, "helloWorld", null, "HelloWorld");
    try expectFilter(pascal, "hello", null, "Hello");
    try expectFilter(pascal, "", null, "");
    try expectFilter(pascal, "a  \n", null, "A \n");
}

test "kebab" {
    try expectFilter(kebab, "Hello World", null, "hello-world");
    try expectFilter(kebab, "helloWorld", null, "hello-world");
    try expectFilter(kebab, "HelloWorld", null, "hello-world");
    try expectFilter(kebab, "hello_world", null, "hello-world");
    try expectFilter(kebab, "hello", null, "hello");
    try expectFilter(kebab, "", null, "");
}

test "snake" {
    try expectFilter(snake, "Hello World", null, "hello_world");
    try expectFilter(snake, "helloWorld", null, "hello_world");
    try expectFilter(snake, "HelloWorld", null, "hello_world");
    try expectFilter(snake, "hello-world", null, "hello_world");
    try expectFilter(snake, "hello", null, "hello");
    try expectFilter(snake, "", null, "");
}

test "uncamel" {
    try expectFilter(uncamel, "camelCase", null, "camel case");
    try expectFilter(uncamel, "PascalCase", null, "pascal case");
    try expectFilter(uncamel, "myHTMLParser", null, "my html parser");
    try expectFilter(uncamel, "hello", null, "hello");
    try expectFilter(uncamel, "", null, "");
    try expectFilter(uncamel, "hello world", null, "hello world");
}

test "trim" {
    try expectFilter(trim, "  hello world  ", null, "hello world");
    try expectFilter(trim, "\n\thello\t\n", null, "hello");
    try expectFilter(trim, "hello", null, "hello");
    try expectFilter(trim, "", null, "");
    try expectFilter(trim, "   ", null, "");
    try expectFilter(trim, "  hello   world  ", null, "hello   world");
}

test "unescape" {
    try expectFilter(unescape, "\\\"hello\\\"", null, "\"hello\"");
    try expectFilter(unescape, "line1\\nline2", null, "line1\nline2");
    try expectFilter(unescape, "plain text", null, "plain text");
    try expectFilter(unescape, "", null, "");
    try expectFilter(unescape, "\\\"one\\\"\\n\\\"two\\\"", null, "\"one\"\n\"two\"");
}

test "truncate" {
    try expectRender("{{ value | truncate:6 }}", "{\"value\":\"abcdefghi\"}", "abcde…");
    try expectRender("{{ value | truncate:2 }}", "{\"value\":\"👨‍👩‍👧 family\"}", "👨‍👩‍👧…");
    try expectRender("{{ value | truncate:(2, \"...\") }}", "{\"value\":\"abcdef\"}", "..");
    try expectRender("{{ value | truncate:(5, \"...\") }}", "{\"value\":\"abcdefgh\"}", "ab...");
    try expectRender("{{ value | truncate:(5, \"\") }}", "{\"value\":\"abcdefgh\"}", "abcde");
    try expectFilter(truncate, "abcdefgh", "(5,\"...\")", "ab...");
    try expectRender("{{ value | truncate:5 }}", "{\"value\":\"abc\"}", "abc");
    try expectRender("{{ value | truncate:0 }}", "{\"value\":\"abc\"}", "");
    try expectRender("{{ value | truncate:3 }}", "{\"value\":123456}", "12…");
    try expectRender("{{ value | truncate:3 }}", "{\"value\":[\"hello\",{\"label\":\"world\",\"count\":2}]}", "[\"he…\",{\"label\":\"wo…\",\"count\":2}]");
    try testing.expectEqual(@as(usize, 1), try validateCodes("{{ value | truncate }}"));
    try testing.expectEqual(@as(usize, 1), try validateCodes("{{ value | truncate:(5, \"…\", \"extra\") }}"));
    try testing.expectEqual(@as(usize, 1), try validateCodes("{{ value | truncate:\"abc\" }}"));
    try testing.expectEqual(@as(usize, 0), try validateCodes("{{ value | truncate:(5, \"…\") }}"));
}

test "truncatewords" {
    try expectRender("{{ value | truncatewords:2 }}", "{\"value\":\"one two three\"}", "one two…");
    try expectFilter(truncatewords, "one two three", "(2,\"...\")", "one two...");
    try expectRender("{{ value | truncatewords:(2, \"...\") }}", "{\"value\":\"  one \\n\\t two   three\"}", "  one \n\t two...");
    try expectRender("{{ value | truncatewords:(2, \"\") }}", "{\"value\":\"one two three\"}", "one two");
    try expectRender("{{ value | truncatewords:3 }}", "{\"value\":\"one two\"}", "one two");
    try expectRender("{{ value | truncatewords:0 }}", "{\"value\":\"one two\"}", "");
}

test "safe_name" {
    try expectFilter(safe_name, "valid-file_name", null, "valid-file_name");
    try expectFilter(safe_name, "file123", null, "file123");
    try expectFilter(safe_name, "", null, "Untitled");
    try expectFilter(safe_name, "file/name", null, "filename");
    try expectFilter(safe_name, "file:name", null, "filename");
    try expectFilter(safe_name, "file\\name", null, "filename");
    try expectFilter(safe_name, "file/name:test?query", null, "filenametestquery");
    try expectFilter(safe_name, "file<>:\"/\\|?*name", "windows", "filename");
    try expectFilter(safe_name, "con", "windows", "_con");
    try expectFilter(safe_name, "name. ", "windows", "name");
    try expectFilter(safe_name, ".hidden", "mac", "_hidden");
    try expectFilter(safe_name, "a#b|c^d[e]f", null, "abcdef");
}

test "safe_name param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    try testing.expect((try validateSafeNameParams(a, null)).valid);
    try testing.expect((try validateSafeNameParams(a, "windows")).valid);
    try testing.expect((try validateSafeNameParams(a, "mac")).valid);
    try testing.expect((try validateSafeNameParams(a, "linux")).valid);
    try testing.expect((try validateSafeNameParams(a, "Windows")).valid);
    const r = try validateSafeNameParams(a, "unix");
    try testing.expect(!r.valid);
    try testing.expect(std.mem.indexOf(u8, r.err.?, "invalid OS") != null);
}

test "strip_md" {
    try expectFilter(strip_md, "**bold** text", null, "bold text");
    try expectFilter(strip_md, "*italic* text", null, "italic text");
    try expectFilter(strip_md, "**bold** and *italic*", null, "bold and italic");
    try expectFilter(strip_md, "# Header", null, "Header");
    try expectFilter(strip_md, "[link](url)", null, "link");
    try expectFilter(strip_md, "[[page]]", null, "page");
    try expectFilter(strip_md, "[[page|alias]]", null, "alias");
    try expectFilter(strip_md, "", null, "");
    try expectFilter(strip_md, "plain text", null, "plain text");
    try expectFilter(strip_md, "`code`", null, "code");
    try expectFilter(strip_md, "- [x] done\n\n\n\n> quote ~~gone~~", null, "done\n\nquote gone");
}

test "decode_uri" {
    try expectFilter(decode_uri, "%E8%BF%99%E6%9C%9F%E5%92%B1%E4%BB%AC", null, "这期咱们");
    try expectFilter(decode_uri, "hello%20world", null, "hello world");
    try expectFilter(decode_uri, "%26%3D%3F", null, "&=?");
    try expectFilter(decode_uri, "hello world", null, "hello world");
    try expectFilter(decode_uri, "这期咱们", null, "这期咱们");
    try expectFilter(decode_uri, "", null, "");
    try expectFilter(decode_uri, "Hello%20%E4%B8%96%E7%95%8C", null, "Hello 世界");
    try expectFilter(decode_uri, "%E0%A4%A", null, "%E0%A4%A");
    try expectFilter(decode_uri, "%", null, "%");
    try expectFilter(decode_uri, "%ZZ", null, "%ZZ");
    try expectFilter(decode_uri, "%C0%80", null, "%C0%80");
    try expectRender("{{ value | decode_uri }}", "{\"value\":[\"hello%20world\",{\"path\":\"a%2Fb\",\"count\":2}]}", "[\"hello world\",{\"path\":\"a/b\",\"count\":2}]");
}

test "encode_uri" {
    try expectFilter(encode_uri, "hello world/你好", null, "hello%20world%2F%E4%BD%A0%E5%A5%BD");
    try expectFilter(encode_uri, "&=?", null, "%26%3D%3F");
    // A lone surrogate cannot be encoded: the text is preserved.
    try expectFilter(encode_uri, "\xed\xa0\x80", null, "\xed\xa0\x80");
    try expectRender("{{ value | encode_uri }}", "{\"value\":[\"hello world\",{\"path\":\"a/b\",\"count\":2}]}", "[\"hello%20world\",{\"path\":\"a%2Fb\",\"count\":2}]");
}

test "replace" {
    try expectFilter(replace, "hello,world", "\",\":\"\"", "helloworld");
    try expectFilter(replace, "a,b,c", "\",\":\"-\"", "a-b-c");
    try expectFilter(replace, "hello!", "\"!\":\"\"", "hello");
    try expectFilter(replace, "100%", "\"%\":\"\"", "100");
    try expectFilter(replace, "hello world", "\"e\":\"a\",\"o\":\"0\"", "hall0 w0rld");
    try expectFilter(replace, "hello world", "\"/[aeiou]/g\":\"*\"", "h*ll* w*rld");
    try expectFilter(replace, "HELLO world", "\"/hello/i\":\"hi\"", "hi world");
    try expectFilter(replace, "a|b a b", "\"/a\\|b/g\":\"x\"", "x a b");
    try expectFilter(replace, "a:b a", "/a:b/g:\"x\"", "x a");
    try expectFilter(replace, "x", "\"x\":\"\\\\n\"", "\\n");
    try expectFilter(replace, "hello", null, "hello");
    try expectFilter(replace, "", "\"a\":\"b\"", "");
    try expectFilter(replace, "hello", "(\"e\":\"a\")", "hallo");
    try expectFilter(replace, "hello:world", "\"\\:\":\"-\"", "hello-world");
    try expectFilter(replace, "a|b", "\"a|b\":\"c\"", "c");
    try expectFilter(replace, "don't stop", "\"don't\":\"do not\"", "do not stop");
    try expectFilter(replace, "a,b and a,b", "\"a\\,b\":\"x\"", "x and x");
    // Without the g flag only the first match is replaced; $-tokens expand.
    try expectFilter(replace, "aaa", "\"/a/\":\"b\"", "baa");
    try expectFilter(replace, "john smith", "\"/(\\w+) (\\w+)/\":\"$2, $1 [$&]\"", "smith, john [john smith]");
    try expectFilter(replace, "abc", "\"\":\"-\"", "-a-b-c-");
}

test "replace via renderer" {
    try expectRender("{{msg|replace:\"e\":\"a\",\"o\":\"0\"}}", "{\"msg\":\"hello world\"}", "hall0 w0rld");
    try expectRender("{{msg|replace:\"h\":\"H\",\" \":\"-\",\"d\":\"D\"}}", "{\"msg\":\"hello world\"}", "Hello-worlD");
    try expectRender("{{msg|replace:(\"e\":\"a\",\"o\":\"0\")}}", "{\"msg\":\"hello world\"}", "hall0 w0rld");
    try expectRender("{{msg|replace:\"don't\":\"do not\"}}", "{\"msg\":\"don't stop\"}", "do not stop");
    try expectRender("{{msg|replace:\"a|b\":\"c\"}}", "{\"msg\":\"a|b\"}", "c");
    try expectRender("{{msg|replace:\"/a\\\\|b/g\":\"x\"}}", "{\"msg\":\"a|b a b\"}", "x a b");
    try expectRender("{{msg|replace:\"x\":\"\\\\\\\\n\"}}", "{\"msg\":\"x\"}", "\\n");
}

test "replace regex disabled and length limits" {
    var h = try Harness.create();
    defer h.destroy();
    const res = try renderTemplate(h, "{{msg|replace:\"/a/g\":\"b\"}}", "{\"msg\":\"aaa\"}", .{ .allow_regex = false });
    try testing.expectEqual(@as(usize, 1), res.errors.len);
    try testing.expectEqualStrings("Regex replacements are disabled", res.errors[0].message);
    // Literal replacements still work, and the length limit is enforced on expansion.
    try expectFilter(replace, "a", "\"a\":\"$&$&\"", "aa");
    var h2 = try Harness.create();
    defer h2.destroy();
    h2.budget = @import("../limits.zig").Budget.init(h2.arena(), .{ .max_value_length = 10 }, &h2.diag);
    try testing.expectError(error.Runtime, h2.call(replace, "aaaaaa", "\"a\":\"bbb\"", null));
}

test "replace param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    try testing.expect((try validateReplaceParams(a, "\"old\":\"new\"")).valid);
    try testing.expect((try validateReplaceParams(a, "\"a\":\"b\",\"c\":\"d\"")).valid);
    try testing.expect((try validateReplaceParams(a, "\"/regex/g\":\"text\"")).valid);
    try testing.expect((try validateReplaceParams(a, "\"text\":")).valid);
    try testing.expect((try validateReplaceParams(a, "/a:b/g:\"text\"")).valid);

    const missing = try validateReplaceParams(a, null);
    try testing.expect(!missing.valid);
    try testing.expect(std.mem.indexOf(u8, missing.err.?, "requires") != null);

    const unquoted = try validateReplaceParams(a, "old:new");
    try testing.expect(!unquoted.valid);
    try testing.expect(std.mem.indexOf(u8, unquoted.err.?, "quoted") != null);

    const no_colon = try validateReplaceParams(a, "\"old\"\"new\"");
    try testing.expect(!no_colon.valid);
    try testing.expect(std.mem.indexOf(u8, no_colon.err.?, "quoted") != null);

    try testing.expectEqual(@as(usize, 0), try validateCodes("{{msg|replace:\"h\":\"H\",\"d\":\"D\"}}"));
    try testing.expectEqual(@as(usize, 0), try validateCodes("{{msg|replace:(\"prefecture\":\"\",\"Prefecture\":\"\")}}"));
}

test "split" {
    try expectFilter(split, "a,b,c", ",", "[\"a\",\"b\",\"c\"]");
    try expectFilter(split, "hello world", " ", "[\"hello\",\"world\"]");
    try expectFilter(split, "abc", null, "[\"a\",\"b\",\"c\"]");
    try expectFilter(split, "", null, "[]");
    // Regex split includes the trailing empty string when the pattern matches at the end.
    try expectFilter(split, "a1b2c3", "[0-9]", "[\"a\",\"b\",\"c\",\"\"]");
    try expectFilter(split, "a|b a b", "\"a\\|b\"", "[\"\",\" a b\"]");
    try expectFilter(split, "hello", ",", "[\"hello\"]");
    // Captures are spliced in; unmatched ones become null.
    try expectFilter(split, "a1b2c", "([0-9])|(x)", "[\"a\",\"1\",null,\"b\",\"2\",null,\"c\"]");
    try expectFilter(split, "ab", "\"\"", "[\"a\",\"b\"]");
}

test "split via renderer" {
    var h = try Harness.create();
    defer h.destroy();
    const res = try renderTemplate(h, "{{msg|split:[0-9]}}", "{\"msg\":\"abc123def456\"}", .{});
    try testing.expectEqual(@as(usize, 0), res.errors.len);
    try testing.expect(std.mem.indexOf(u8, res.output, "abc") != null);
    try testing.expect(std.mem.indexOf(u8, res.output, "def") != null);
    try expectRender("{{msg|split:\"a\\\\|b\"}}", "{\"msg\":\"a|b a b\"}", "[\"\",\" a b\"]");
    // With regexes disabled the separator is literal.
    var h2 = try Harness.create();
    defer h2.destroy();
    const lit = try renderTemplate(h2, "{{msg|split:\"[0-9]\"}}", "{\"msg\":\"a[0-9]b1\"}", .{ .allow_regex = false });
    try testing.expectEqualStrings("[\"a\",\"b1\"]", lit.output);
}

test "template" {
    try expectFilter(template, "[{\"name\":\"Ada\"}]", "\"C:\\\\path ${name}\"", "C:\\\\path Ada");
    try expectFilter(template, "[{\"name\":\"Ada\",\"n\":2},{\"name\":\"Bob\"}]", "\"${name} ${n}\"", "Ada 2\n\nBob");
    try expectFilter(template, "{\"a\":{\"b\":1}}", "\"v=${a.b}\\n\\nend\"", "v=1\nend");
    try expectFilter(template, "name: Ada, age: \"42\"", "\"${name}/${age}/${str}\"", "Ada/42/name: Ada, age: \"42\"");
    try expectFilter(template, "plain", "\"${str}!\"", "plain!");
    try expectFilter(template, "plain", null, "plain");
}
