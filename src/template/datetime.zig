//! Calendar math and a dayjs-compatible date model for the `date` and
//! `date_modify` filters. Everything is UTC, English only.
//!
//! A time value is milliseconds since the Unix epoch (an `i64`); `null` stands
//! for JavaScript's "Invalid Date". Parsing follows what dayjs does with the
//! host timezone fixed to UTC: the dayjs ISO-ish regex, then a port of V8's
//! legacy `Date.parse` day/time composer for everything else.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const regex = @import("regex.zig");

pub const ms_per_day: i64 = 86_400_000;
pub const ms_per_week: i64 = 7 * ms_per_day;
pub const max_time: i64 = 8_640_000_000_000_000;

pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
pub const weekday_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

// ---------------------------------------------------------------------------
// Civil calendar
// ---------------------------------------------------------------------------

/// Days since 1970-01-01 of a proleptic Gregorian date (`m` is 1..12).
pub fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { y: i64, m: u8, d: u8 };

pub fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = if (m <= 2) y + 1 else y, .m = @intCast(m), .d = @intCast(d) };
}

pub fn isLeap(y: i64) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

pub fn daysInMonth(y: i64, m0: i64) i64 {
    return switch (m0) {
        0, 2, 4, 6, 7, 9, 11 => 31,
        3, 5, 8, 10 => 30,
        else => if (isLeap(y)) 29 else 28,
    };
}

pub const Fields = struct {
    y: i64,
    /// 0-based month.
    mo: u8,
    d: u8,
    /// 0 = Sunday.
    wd: u8,
    h: u8,
    mi: u8,
    s: u8,
    ms: u16,
};

pub fn fields(t: i64) Fields {
    const days = @divFloor(t, ms_per_day);
    const tod = t - days * ms_per_day;
    const c = civilFromDays(days);
    return .{
        .y = c.y,
        .mo = c.m - 1,
        .d = c.d,
        .wd = @intCast(@mod(days + 4, 7)),
        .h = @intCast(@divFloor(tod, 3_600_000)),
        .mi = @intCast(@divFloor(@mod(tod, 3_600_000), 60_000)),
        .s = @intCast(@divFloor(@mod(tod, 60_000), 1000)),
        .ms = @intCast(@mod(tod, 1000)),
    };
}

fn clip(t: i128) ?i64 {
    if (t > max_time or t < -max_time) return null;
    return @intCast(t);
}

/// `Date.UTC`-style construction with JavaScript overflow semantics (month,
/// day, hour, ... may be out of range and roll over). Year is used as is.
pub fn makeTime(y: i128, mo0: i128, d: i128, h: i128, mi: i128, s: i128, ms: i128) ?i64 {
    const lim: i128 = 1_000_000_000_000;
    if (@abs(y) > lim or @abs(mo0) > lim or @abs(d) > lim or @abs(h) > lim or @abs(mi) > lim or @abs(s) > lim or @abs(ms) > lim) return null;
    const ym = y * 12 + mo0;
    const yy = @divFloor(ym, 12);
    const mm = @mod(ym, 12);
    if (@abs(yy) > 400_000) return null;
    const days: i128 = daysFromCivil(@intCast(yy), @intCast(mm + 1), 1) + (d - 1);
    return clip(days * ms_per_day + h * 3_600_000 + mi * 60_000 + s * 1000 + ms);
}

/// `new Date(y, m, d, h, mi, s, ms)`: years 0..99 mean 1900..1999.
fn dateCtor(y: i128, mo0: i128, d: i128, h: i128, mi: i128, s: i128, ms: i128) ?i64 {
    const yy = if (y >= 0 and y <= 99) y + 1900 else y;
    return makeTime(yy, mo0, d, h, mi, s, ms);
}

pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
}

// ---------------------------------------------------------------------------
// Week numbers (dayjs weekOfYear / isoWeek plugins, English locale)
// ---------------------------------------------------------------------------

/// dayjs builds "start of year/week" with `new Date(year, ...)`, which maps the
/// years 0..99 to 1900..1999. The week plugins inherit that, so for those
/// years the numbers below are computed on the shifted dates, as dayjs does.
fn dateYearShift(y: i64) i64 {
    return if (y >= 0 and y <= 99) y + 1900 else y;
}

pub fn weekOfYear(t: i64) i64 {
    const f = fields(t);
    if (f.y >= 0 and f.y <= 99) {
        const mapped = makeTime(f.y + 1900, f.mo, @as(i128, f.d) - f.wd, 0, 0, 0, 0).?;
        return weekOfYear(mapped);
    }
    if (f.mo == 11 and f.d > 25) {
        // Out-of-range neighbours are Invalid Date in dayjs; comparisons with them are false.
        if (makeTime(f.y + 1, 0, 1, 0, 0, 0, 0)) |next_jan1| {
            if (makeTime(f.y, 11, @as(i128, f.d) + (6 - @as(i128, f.wd)), 23, 59, 59, 999)) |end_of_week| {
                if (next_jan1 < end_of_week) return 1;
            }
        }
    }
    const jan1 = makeTime(f.y, 0, 1, 0, 0, 0, 0) orelse return 0;
    const jan1_wd = fields(jan1).wd;
    const year_start_week = jan1 - @as(i64, jan1_wd) * ms_per_day - 1;
    const diff = t - year_start_week;
    return @divFloor(diff + ms_per_week - 1, ms_per_week);
}

pub fn isoWeekYear(t: i64) i64 {
    const f = fields(t);
    const iso: i64 = if (f.wd == 0) 7 else f.wd;
    const thursday = @divFloor(t, ms_per_day) + (4 - iso);
    return civilFromDays(thursday).y;
}

pub fn isoWeek(t: i64) i64 {
    const f = fields(t);
    const iso: i64 = if (f.wd == 0) 7 else f.wd;
    const thursday_ms = t + (4 - iso) * ms_per_day;
    const year = civilFromDays(@divFloor(thursday_ms, ms_per_day)).y;
    const jan1 = daysFromCivil(dateYearShift(year), 1, 1);
    const jan1_wd: i64 = @mod(jan1 + 4, 7);
    const jan1_iso: i64 = if (jan1_wd == 0) 7 else jan1_wd;
    var plus = 4 - jan1_iso;
    if (jan1_iso > 4) plus += 7;
    return @divTrunc(thursday_ms - (jan1 + plus) * ms_per_day, ms_per_week) + 1;
}

// ---------------------------------------------------------------------------
// Arithmetic (dayjs add)
// ---------------------------------------------------------------------------

pub const Unit = enum { year, month, week, day, hour, minute, second, other_ms };

/// dayjs `prettyUnit` + the unit switch in `add`; unknown units fall through to
/// "add that many milliseconds", exactly like dayjs.
pub fn unitFromName(name: []const u8) Unit {
    const special = [_]struct { []const u8, Unit }{
        .{ "M", .month },     .{ "y", .year },     .{ "w", .week },   .{ "d", .day },
        .{ "D", .other_ms },  .{ "h", .hour },     .{ "m", .minute }, .{ "s", .second },
        .{ "ms", .other_ms }, .{ "Q", .other_ms },
    };
    for (special) |sp| if (std.mem.eql(u8, name, sp[0])) return sp[1];
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return .other_ms;
    var n = name.len;
    for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    if (n > 0 and buf[n - 1] == 's') n -= 1;
    const l = buf[0..n];
    const names = [_]struct { []const u8, Unit }{
        .{ "year", .year }, .{ "month", .month },   .{ "week", .week },     .{ "day", .day },
        .{ "hour", .hour }, .{ "minute", .minute }, .{ "second", .second },
    };
    for (names) |nm| if (std.mem.eql(u8, l, nm[0])) return nm[1];
    return .other_ms;
}

fn amountToInt(x: f64) ?i128 {
    if (!std.math.isFinite(x) or @abs(x) > 1e13) return null;
    return @intFromFloat(@round(x));
}

/// dayjs `add(number, unit)`; null when the result is out of range.
pub fn add(t: i64, number: f64, unit: Unit) ?i64 {
    const f = fields(t);
    switch (unit) {
        .month, .year => {
            const n = amountToInt(number) orelse return null;
            const total: i128 = switch (unit) {
                .month => @as(i128, f.y) * 12 + f.mo + n,
                else => @as(i128, f.y) * 12 + f.mo + n * 12,
            };
            if (@abs(total) > 4_000_000) return null;
            const yy = @divFloor(total, 12);
            const mm = @mod(total, 12);
            const dim = daysInMonth(@intCast(yy), @intCast(mm));
            const day: i128 = @min(@as(i128, f.d), dim);
            return makeTime(yy, mm, day, f.h, f.mi, f.s, f.ms);
        },
        .day, .week => {
            const mult: f64 = if (unit == .week) 7 else 1;
            const n = amountToInt(mult * number) orelse return null;
            return makeTime(f.y, f.mo, @as(i128, f.d) + n, f.h, f.mi, f.s, f.ms);
        },
        .hour, .minute, .second, .other_ms => {
            const step: f64 = switch (unit) {
                .hour => 3_600_000,
                .minute => 60_000,
                .second => 1000,
                else => 1,
            };
            const delta = number * step;
            if (!std.math.isFinite(delta) or @abs(delta) > 1e17) return null;
            return clip(@as(i128, t) + @as(i128, @intFromFloat(delta)));
        },
    }
}

// ---------------------------------------------------------------------------
// Formatting (dayjs format + advancedFormat + isoWeek + weekOfYear)
// ---------------------------------------------------------------------------

pub const FormatError = error{ OutOfMemory, UnsupportedToken };

fn padInt(arena: Allocator, out: *std.ArrayList(u8), v: i64, width: usize) Allocator.Error!void {
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    if (s.len < width) try out.appendNTimes(arena, '0', width - s.len);
    try out.appendSlice(arena, s);
}

fn ordinalSuffix(n: i64) []const u8 {
    const v = @mod(n, 100);
    const s = [_][]const u8{ "th", "st", "nd", "rd" };
    if (v >= 20) {
        const i = @mod(v - 20, 10);
        return if (i <= 3) s[@intCast(i)] else s[0];
    }
    return if (v <= 3) s[@intCast(v)] else s[0];
}

/// Matches `\[([^\]]+)]` at `i`; returns the index of the closing bracket.
fn bracketClose(s: []const u8, i: usize) ?usize {
    if (i >= s.len or s[i] != '[') return null;
    var j = i + 1;
    while (j < s.len and s[j] != ']') j += 1;
    if (j > i + 1 and j < s.len) return j;
    return null;
}

fn countRun(s: []const u8, i: usize, c: u8, max: usize) usize {
    var n: usize = 0;
    while (i + n < s.len and s[i + n] == c and n < max) n += 1;
    return n;
}

/// First pass: the advancedFormat plugin (Q, wo, w, W, k, X, x, Do, GGGG ...).
fn advancedPass(arena: Allocator, t: i64, fmt: []const u8) FormatError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const f = fields(t);
    var i: usize = 0;
    while (i < fmt.len) {
        if (bracketClose(fmt, i)) |close| {
            try out.appendSlice(arena, fmt[i .. close + 1]);
            i = close + 1;
            continue;
        }
        const c = fmt[i];
        switch (c) {
            'Q' => {
                try padInt(arena, &out, @divFloor(@as(i64, f.mo) + 3, 3), 1);
                i += 1;
            },
            'w' => {
                if (i + 1 < fmt.len and fmt[i + 1] == 'o') {
                    try out.append(arena, '[');
                    try padInt(arena, &out, weekOfYear(t), 1);
                    try out.appendSlice(arena, ordinalSuffix(weekOfYear(t)));
                    try out.append(arena, ']');
                    i += 2;
                } else if (i + 1 < fmt.len and fmt[i + 1] == 'w') {
                    try padInt(arena, &out, weekOfYear(t), 2);
                    i += 2;
                } else {
                    try padInt(arena, &out, weekOfYear(t), 1);
                    i += 1;
                }
            },
            'W' => {
                if (i + 1 < fmt.len and fmt[i + 1] == 'W') {
                    try padInt(arena, &out, isoWeek(t), 2);
                    i += 2;
                } else {
                    try padInt(arena, &out, isoWeek(t), 1);
                    i += 1;
                }
            },
            'z' => return error.UnsupportedToken,
            'g' => {
                if (countRun(fmt, i, 'g', 4) == 4) return error.UnsupportedToken;
                try out.append(arena, c);
                i += 1;
            },
            'G' => {
                if (countRun(fmt, i, 'G', 4) == 4) {
                    try padInt(arena, &out, isoWeekYear(t), 1);
                    i += 4;
                } else {
                    try out.append(arena, c);
                    i += 1;
                }
            },
            'D' => {
                if (i + 1 < fmt.len and fmt[i + 1] == 'o') {
                    try out.append(arena, '[');
                    try padInt(arena, &out, f.d, 1);
                    try out.appendSlice(arena, ordinalSuffix(f.d));
                    try out.append(arena, ']');
                    i += 2;
                } else {
                    try out.append(arena, c);
                    i += 1;
                }
            },
            'X' => {
                try padInt(arena, &out, @divFloor(t, 1000), 1);
                i += 1;
            },
            'x' => {
                try padInt(arena, &out, t, 1);
                i += 1;
            },
            'k' => {
                const n = countRun(fmt, i, 'k', 2);
                const hv: i64 = if (f.h == 0) 24 else f.h;
                try padInt(arena, &out, hv, n);
                i += n;
            },
            else => {
                try out.append(arena, c);
                i += 1;
            },
        }
    }
    return out.items;
}

/// Format `t` with a dayjs format string. A null time formats as "Invalid Date".
pub fn format(arena: Allocator, t_opt: ?i64, fmt_in: []const u8) FormatError![]const u8 {
    const t = t_opt orelse return "Invalid Date";
    const fmt_str = if (fmt_in.len == 0) "YYYY-MM-DDTHH:mm:ssZ" else fmt_in;
    const pre = try advancedPass(arena, t, fmt_str);
    const f = fields(t);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < pre.len) {
        if (bracketClose(pre, i)) |close| {
            try out.appendSlice(arena, pre[i + 1 .. close]);
            i = close + 1;
            continue;
        }
        const c = pre[i];
        switch (c) {
            'Y' => {
                if (countRun(pre, i, 'Y', 4) >= 4) {
                    try padInt(arena, &out, f.y, 4);
                    i += 4;
                } else if (countRun(pre, i, 'Y', 2) == 2) {
                    var buf: [24]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d}", .{f.y}) catch unreachable;
                    try out.appendSlice(arena, if (s.len > 2) s[s.len - 2 ..] else s);
                    i += 2;
                } else {
                    try out.append(arena, c);
                    i += 1;
                }
            },
            'M' => {
                const n = countRun(pre, i, 'M', 4);
                switch (n) {
                    1 => try padInt(arena, &out, @as(i64, f.mo) + 1, 1),
                    2 => try padInt(arena, &out, @as(i64, f.mo) + 1, 2),
                    3 => try out.appendSlice(arena, month_names[f.mo][0..3]),
                    else => try out.appendSlice(arena, month_names[f.mo]),
                }
                i += n;
            },
            'D' => {
                const n = countRun(pre, i, 'D', 2);
                try padInt(arena, &out, f.d, n);
                i += n;
            },
            'd' => {
                const n = countRun(pre, i, 'd', 4);
                switch (n) {
                    1 => try padInt(arena, &out, f.wd, 1),
                    2 => try out.appendSlice(arena, weekday_names[f.wd][0..2]),
                    3 => try out.appendSlice(arena, weekday_names[f.wd][0..3]),
                    else => try out.appendSlice(arena, weekday_names[f.wd]),
                }
                i += n;
            },
            'H' => {
                const n = countRun(pre, i, 'H', 2);
                try padInt(arena, &out, f.h, n);
                i += n;
            },
            'h' => {
                const n = countRun(pre, i, 'h', 2);
                const h12: i64 = if (f.h % 12 == 0) 12 else f.h % 12;
                try padInt(arena, &out, h12, n);
                i += n;
            },
            'a' => {
                try out.appendSlice(arena, if (f.h < 12) "am" else "pm");
                i += 1;
            },
            'A' => {
                try out.appendSlice(arena, if (f.h < 12) "AM" else "PM");
                i += 1;
            },
            'm' => {
                const n = countRun(pre, i, 'm', 2);
                try padInt(arena, &out, f.mi, n);
                i += n;
            },
            's' => {
                const n = countRun(pre, i, 's', 2);
                try padInt(arena, &out, f.s, n);
                i += n;
            },
            'Z' => {
                const n = countRun(pre, i, 'Z', 2);
                try out.appendSlice(arena, if (n == 1) "+00:00" else "+0000");
                i += n;
            },
            'S' => {
                if (countRun(pre, i, 'S', 3) == 3) {
                    try padInt(arena, &out, f.ms, 3);
                    i += 3;
                } else {
                    try out.append(arena, c);
                    i += 1;
                }
            },
            else => {
                try out.append(arena, c);
                i += 1;
            },
        }
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// V8 `Date.parse` (ES5 ISO form and the legacy fallback), UTC
// ---------------------------------------------------------------------------

const Tok = union(enum) {
    end,
    number: struct { value: i64, len: usize },
    symbol: u8,
    keyword: struct { kind: KwKind, value: i32, len: usize },
    whitespace,
    unknown,
};

const KwKind = enum { month_name, am_pm, time_zone, time_sep, none };

const Scanner = struct {
    s: []const u8,
    pos: usize = 0,

    fn scanAt(self: Scanner, at: usize) struct { tok: Tok, next: usize } {
        const s = self.s;
        var p = at;
        if (p >= s.len) return .{ .tok = .end, .next = p };
        const c = s[p];
        if (std.ascii.isDigit(c)) {
            while (p < s.len and s[p] == '0') p += 1;
            var n: i64 = 0;
            var digits: usize = 0;
            while (p < s.len and std.ascii.isDigit(s[p])) : (p += 1) {
                if (digits < 9) n = n * 10 + (s[p] - '0');
                digits += 1;
            }
            return .{ .tok = .{ .number = .{ .value = n, .len = p - at } }, .next = p };
        }
        switch (c) {
            ':', '-', '+', '.', ')' => return .{ .tok = .{ .symbol = c }, .next = p + 1 },
            else => {},
        }
        const d = js.decodeAt(s, p);
        const is_space = js.isJsSpace(d.cp);
        if (c >= 'A' and !is_space) {
            var buf: [3]u8 = .{ 0, 0, 0 };
            var len: usize = 0;
            while (p < s.len) {
                const dd = js.decodeAt(s, p);
                if (s[p] < 'A' or js.isJsSpace(dd.cp)) break;
                if (len < 3) buf[len] = if (s[p] < 0x80) std.ascii.toLower(s[p]) else 0xff;
                len += 1;
                p += dd.len;
            }
            const kw = lookupKeyword(buf, len);
            return .{ .tok = .{ .keyword = .{ .kind = kw.kind, .value = kw.value, .len = len } }, .next = p };
        }
        if (is_space) {
            while (p < s.len) {
                const dd = js.decodeAt(s, p);
                if (!js.isJsSpace(dd.cp)) break;
                p += dd.len;
            }
            return .{ .tok = .whitespace, .next = p };
        }
        if (c == '(') {
            var balance: i32 = 0;
            while (true) {
                if (p >= s.len) break;
                if (s[p] == ')') balance -= 1 else if (s[p] == '(') balance += 1;
                p += 1;
                if (balance <= 0) break;
            }
            return .{ .tok = .unknown, .next = p };
        }
        return .{ .tok = .unknown, .next = p + js.decodeAt(s, p).len };
    }

    fn peek(self: Scanner) Tok {
        return self.scanAt(self.pos).tok;
    }

    fn next(self: *Scanner) Tok {
        const r = self.scanAt(self.pos);
        self.pos = r.next;
        return r.tok;
    }

    fn skipSymbol(self: *Scanner, c: u8) bool {
        const r = self.scanAt(self.pos);
        if (r.tok == .symbol and r.tok.symbol == c) {
            self.pos = r.next;
            return true;
        }
        return false;
    }
};

const Keyword = struct { name: []const u8, kind: KwKind, value: i32 };
const keywords = [_]Keyword{
    .{ .name = "jan", .kind = .month_name, .value = 1 },
    .{ .name = "feb", .kind = .month_name, .value = 2 },
    .{ .name = "mar", .kind = .month_name, .value = 3 },
    .{ .name = "apr", .kind = .month_name, .value = 4 },
    .{ .name = "may", .kind = .month_name, .value = 5 },
    .{ .name = "jun", .kind = .month_name, .value = 6 },
    .{ .name = "jul", .kind = .month_name, .value = 7 },
    .{ .name = "aug", .kind = .month_name, .value = 8 },
    .{ .name = "sep", .kind = .month_name, .value = 9 },
    .{ .name = "oct", .kind = .month_name, .value = 10 },
    .{ .name = "nov", .kind = .month_name, .value = 11 },
    .{ .name = "dec", .kind = .month_name, .value = 12 },
    .{ .name = "am", .kind = .am_pm, .value = 0 },
    .{ .name = "pm", .kind = .am_pm, .value = 12 },
    .{ .name = "ut", .kind = .time_zone, .value = 0 },
    .{ .name = "utc", .kind = .time_zone, .value = 0 },
    .{ .name = "z", .kind = .time_zone, .value = 0 },
    .{ .name = "gmt", .kind = .time_zone, .value = 0 },
    .{ .name = "cdt", .kind = .time_zone, .value = -5 },
    .{ .name = "cst", .kind = .time_zone, .value = -6 },
    .{ .name = "edt", .kind = .time_zone, .value = -4 },
    .{ .name = "est", .kind = .time_zone, .value = -5 },
    .{ .name = "mdt", .kind = .time_zone, .value = -6 },
    .{ .name = "mst", .kind = .time_zone, .value = -7 },
    .{ .name = "pdt", .kind = .time_zone, .value = -7 },
    .{ .name = "pst", .kind = .time_zone, .value = -8 },
    .{ .name = "t", .kind = .time_sep, .value = 0 },
};

fn lookupKeyword(buf: [3]u8, len: usize) struct { kind: KwKind, value: i32 } {
    for (keywords) |k| {
        var pre: [3]u8 = .{ 0, 0, 0 };
        @memcpy(pre[0..k.name.len], k.name);
        if (std.mem.eql(u8, &pre, &buf) and (len <= 3 or k.kind == .month_name)) return .{ .kind = k.kind, .value = k.value };
    }
    return .{ .kind = .none, .value = 0 };
}

const DayComposer = struct {
    comp: [3]i64 = .{ 0, 0, 0 },
    index: usize = 0,
    named_month: i64 = -1,
    is_iso: bool = false,

    fn add(self: *DayComposer, n: i64) bool {
        if (self.index < 3) {
            self.comp[self.index] = n;
            self.index += 1;
            return true;
        }
        return false;
    }

    fn isEmpty(self: DayComposer) bool {
        return self.index == 0;
    }

    fn write(self: *DayComposer) ?struct { y: i64, mo0: i64, d: i64 } {
        if (self.index < 1) return null;
        while (self.index < 3) {
            self.comp[self.index] = 1;
            self.index += 1;
        }
        var year: i64 = 0;
        var month: i64 = -1;
        var day: i64 = -1;
        if (self.named_month == -1) {
            if (self.is_iso or !isDay(self.comp[0])) {
                year = self.comp[0];
                month = self.comp[1];
                day = self.comp[2];
            } else {
                month = self.comp[0];
                day = self.comp[1];
                year = self.comp[2];
            }
        } else {
            month = self.named_month;
            if (!isDay(self.comp[0])) {
                year = self.comp[0];
                day = self.comp[1];
            } else {
                day = self.comp[0];
                year = self.comp[1];
            }
        }
        if (!self.is_iso) {
            if (year >= 0 and year <= 49) year += 2000 else if (year >= 50 and year <= 99) year += 1900;
        }
        if (!isMonth(month) or !isDay(day)) return null;
        return .{ .y = year, .mo0 = month - 1, .d = day };
    }
};

fn isDay(x: i64) bool {
    return x >= 1 and x <= 31;
}
fn isMonth(x: i64) bool {
    return x >= 1 and x <= 12;
}
fn isHour(x: i64) bool {
    return x >= 0 and x <= 23;
}
fn isMinute(x: i64) bool {
    return x >= 0 and x <= 59;
}
fn isMillisecond(x: i64) bool {
    return x >= 0 and x <= 999;
}

const TimeComposer = struct {
    comp: [4]i64 = .{ 0, 0, 0, 0 },
    index: usize = 0,
    hour_offset: ?i64 = null,

    fn isEmpty(self: TimeComposer) bool {
        return self.index == 0;
    }
    fn isExpecting(self: TimeComposer, n: i64) bool {
        return (self.index == 1 and isMinute(n)) or (self.index == 2 and isMinute(n)) or (self.index == 3 and isMillisecond(n));
    }
    fn add(self: *TimeComposer, n: i64) bool {
        if (self.index < 4) {
            self.comp[self.index] = n;
            self.index += 1;
            return true;
        }
        return false;
    }
    fn addFinal(self: *TimeComposer, n: i64) bool {
        if (!self.add(n)) return false;
        while (self.index < 4) {
            self.comp[self.index] = 0;
            self.index += 1;
        }
        return true;
    }
    fn write(self: *TimeComposer) ?struct { h: i64, mi: i64, s: i64, ms: i64 } {
        while (self.index < 4) {
            self.comp[self.index] = 0;
            self.index += 1;
        }
        var hour = self.comp[0];
        const minute = self.comp[1];
        const second = self.comp[2];
        const millisecond = self.comp[3];
        if (self.hour_offset) |off| {
            if (hour < 0 or hour > 12) return null;
            hour = @mod(hour, 12) + off;
        }
        if (!isHour(hour) or !isMinute(minute) or !isMinute(second) or !isMillisecond(millisecond)) {
            if (hour != 24 or minute != 0 or second != 0 or millisecond != 0) return null;
        }
        return .{ .h = hour, .mi = minute, .s = second, .ms = millisecond };
    }
};

const TzComposer = struct {
    sign: ?i64 = null,
    hour: ?i64 = null,
    minute: ?i64 = null,

    fn set(self: *TzComposer, offset_hours: i64) void {
        self.sign = if (offset_hours < 0) -1 else 1;
        self.hour = if (offset_hours < 0) -offset_hours else offset_hours;
        self.minute = 0;
    }
    fn isExpecting(self: TzComposer, n: i64) bool {
        return self.hour != null and self.minute == null and isMinute(n);
    }
    fn isUtc(self: TzComposer) bool {
        return self.hour != null and self.hour.? == 0 and self.minute != null and self.minute.? == 0;
    }
    fn isEmpty(self: TzComposer) bool {
        return self.hour == null;
    }
    fn offsetSeconds(self: TzComposer) ?i64 {
        const sign = self.sign orelse return null;
        return sign * ((self.hour orelse 0) * 3600 + (self.minute orelse 0) * 60);
    }
};

fn readMilliseconds(n: i64, len_in: usize) i64 {
    var number = n;
    var len = len_in;
    if (len < 3) {
        if (len == 1) number *= 100 else if (len == 2) number *= 10;
    } else if (len > 3) {
        if (len > 9) len = 9;
        var factor: i64 = 1;
        while (true) {
            factor *= 10;
            len -= 1;
            if (len <= 3) break;
        }
        number = @divTrunc(number, factor);
    }
    return number;
}

fn isFixedNumber(t: Tok, len: usize) bool {
    return t == .number and t.number.len == len;
}

const Composers = struct {
    day: DayComposer = .{},
    time: TimeComposer = .{},
    tz: TzComposer = .{},
};

const Es5Outcome = union(enum) {
    /// The whole string was an ES5 date-time string.
    done,
    /// Not a valid ES5 string and the legacy parser must not try.
    invalid,
    /// Not ES5 after all: continue the legacy parser with this token and the
    /// day components read so far.
    cont: Tok,
};

/// V8's `ParseES5DateTime`: `[+-yy]yyyy[-MM[-DD]][THH:mm[:ss[.sss]][Z|+hh:mm]]`.
fn parseEs5(sc: *Scanner, c: *Composers) Es5Outcome {
    const first = sc.peek();
    if (first == .symbol and (first.symbol == '+' or first.symbol == '-')) {
        const sign_token = sc.next();
        if (!isFixedNumber(sc.peek(), 6)) return .{ .cont = sign_token };
        const year = sc.next().number.value;
        if (first.symbol == '-' and year == 0) return .{ .cont = sign_token };
        _ = c.day.add(if (first.symbol == '-') -year else year);
    } else if (isFixedNumber(first, 4)) {
        _ = c.day.add(sc.next().number.value);
    } else return .{ .cont = sc.next() };

    if (sc.skipSymbol('-')) {
        const p = sc.peek();
        if (!isFixedNumber(p, 2) or !isMonth(p.number.value)) return .{ .cont = sc.next() };
        _ = c.day.add(sc.next().number.value);
        if (sc.skipSymbol('-')) {
            const q = sc.peek();
            if (!isFixedNumber(q, 2) or !isDay(q.number.value)) return .{ .cont = sc.next() };
            _ = c.day.add(sc.next().number.value);
        }
    }
    const pk = sc.peek();
    if (!(pk == .keyword and pk.keyword.kind == .time_sep)) {
        if (pk != .end) return .{ .cont = sc.next() };
    } else {
        _ = sc.next();
        var p = sc.peek();
        if (!isFixedNumber(p, 2) or p.number.value < 0 or p.number.value > 24) return .invalid;
        const hour_is_24 = p.number.value == 24;
        _ = c.time.add(sc.next().number.value);
        if (!sc.skipSymbol(':')) return .invalid;
        p = sc.peek();
        if (!isFixedNumber(p, 2) or !isMinute(p.number.value) or (hour_is_24 and p.number.value > 0)) return .invalid;
        _ = c.time.add(sc.next().number.value);
        if (sc.skipSymbol(':')) {
            p = sc.peek();
            if (!isFixedNumber(p, 2) or !isMinute(p.number.value) or (hour_is_24 and p.number.value > 0)) return .invalid;
            _ = c.time.add(sc.next().number.value);
            if (sc.skipSymbol('.')) {
                p = sc.peek();
                if (p != .number or (hour_is_24 and p.number.value > 0)) return .invalid;
                const t = sc.next().number;
                _ = c.time.add(readMilliseconds(t.value, t.len));
            }
        }
        p = sc.peek();
        if (p == .keyword and p.keyword.kind == .time_zone and p.keyword.len == 1) {
            _ = sc.next();
            c.tz.set(0);
        } else if (p == .symbol and (p.symbol == '+' or p.symbol == '-')) {
            c.tz.sign = if (sc.next().symbol == '+') 1 else -1;
            const q = sc.peek();
            if (isFixedNumber(q, 4)) {
                const hm = sc.next().number.value;
                c.tz.hour = @divTrunc(hm, 100);
                c.tz.minute = @mod(hm, 100);
            } else {
                if (!isFixedNumber(q, 2) or !isHour(q.number.value)) return .invalid;
                c.tz.hour = sc.next().number.value;
                if (!sc.skipSymbol(':')) return .invalid;
                const r = sc.peek();
                if (!isFixedNumber(r, 2) or !isMinute(r.number.value)) return .invalid;
                c.tz.minute = sc.next().number.value;
            }
        }
        if (sc.peek() != .end) return .invalid;
    }
    if (c.tz.isEmpty() and c.time.isEmpty()) c.tz.set(0);
    c.day.is_iso = true;
    return .done;
}

fn composeV8(c: *Composers) ?i64 {
    const dw = c.day.write() orelse return null;
    const tw = c.time.write() orelse return null;
    const base = makeTime(dw.y, dw.mo0, dw.d, tw.h, tw.mi, tw.s, tw.ms) orelse return null;
    if (c.tz.offsetSeconds()) |off| return clip(@as(i128, base) - @as(i128, off) * 1000);
    return base;
}

/// V8's legacy date parser (the fallback of `Date.parse`), continuing from `first`.
fn parseLegacy(sc: *Scanner, c: *Composers, first: Tok) ?i64 {
    const day = &c.day;
    const time = &c.time;
    const tz = &c.tz;
    var has_read_number = !day.isEmpty();
    var token = first;
    while (token != .end) : (token = sc.next()) {
        switch (token) {
            .number => |num| {
                has_read_number = true;
                const n = num.value;
                if (sc.skipSymbol(':')) {
                    if (sc.skipSymbol(':')) {
                        if (!time.isEmpty()) return null;
                        _ = time.add(n);
                        _ = time.add(0);
                    } else {
                        if (!time.add(n)) return null;
                        const pk = sc.peek();
                        if (pk == .symbol and pk.symbol == '.') _ = sc.next();
                    }
                } else if (sc.skipSymbol('.') and time.isExpecting(n)) {
                    _ = time.add(n);
                    const pk = sc.peek();
                    if (pk != .number) return null;
                    const m = sc.next().number;
                    const ms = readMilliseconds(m.value, m.len);
                    if (ms < 0) return null;
                    if (!time.addFinal(ms)) return null;
                } else if (tz.isExpecting(n)) {
                    tz.minute = n;
                } else if (time.isExpecting(n)) {
                    if (!time.addFinal(n)) return null;
                    const pk = sc.peek();
                    const ok = pk == .end or pk == .whitespace or
                        (pk == .keyword and pk.keyword.kind == .time_zone and pk.keyword.len == 1) or
                        (pk == .symbol and (pk.symbol == '+' or pk.symbol == '-'));
                    if (!ok) return null;
                } else {
                    if (!day.add(n)) return null;
                    _ = sc.skipSymbol('-');
                }
            },
            .keyword => |kw| {
                if (kw.kind == .am_pm and !time.isEmpty()) {
                    time.hour_offset = kw.value;
                } else if (kw.kind == .month_name) {
                    day.named_month = kw.value;
                    _ = sc.skipSymbol('-');
                } else if (kw.kind == .time_zone and has_read_number) {
                    tz.set(kw.value);
                } else {
                    if (has_read_number) return null;
                    if (sc.peek() == .number) return null;
                }
            },
            .symbol => |sym| {
                if ((sym == '+' or sym == '-') and (tz.isUtc() or !time.isEmpty())) {
                    tz.sign = if (sym == '-') -1 else 1;
                    var n: i64 = 0;
                    var length: usize = 0;
                    if (sc.peek() == .number) {
                        const nt = sc.next().number;
                        length = nt.len;
                        n = nt.value;
                    }
                    has_read_number = true;
                    const pk = sc.peek();
                    if (pk == .symbol and pk.symbol == ':') {
                        tz.hour = n;
                        tz.minute = null;
                    } else if (length == 2 or length == 1) {
                        tz.hour = n;
                        tz.minute = 0;
                    } else if (length == 4 or length == 3) {
                        tz.hour = @divTrunc(n, 100);
                        tz.minute = @mod(n, 100);
                    } else return null;
                } else if ((sym == '+' or sym == '-' or sym == ')') and has_read_number) {
                    return null;
                }
            },
            else => {},
        }
    }
    return composeV8(c);
}

/// `new Date(string)` under UTC.
pub fn parseV8(s: []const u8) ?i64 {
    var sc: Scanner = .{ .s = s };
    var c: Composers = .{};
    switch (parseEs5(&sc, &c)) {
        .done => return composeV8(&c),
        .invalid => return null,
        .cont => |tok| return parseLegacy(&sc, &c, tok),
    }
}

// ---------------------------------------------------------------------------
// dayjs(string) with the host timezone fixed to UTC
// ---------------------------------------------------------------------------

/// JavaScript `\s` as the inside of a character class.
pub const ws_class = "\\t\\n\\x0b\\x0c\\r \\x{a0}\\x{1680}\\x{2000}-\\x{200a}\\x{2028}\\x{2029}\\x{202f}\\x{205f}\\x{3000}\\x{feff}";

const parse_pattern = "^([0-9]{4})[-/]?([0-9]{1,2})?[-/]?([0-9]{0,2})[Tt" ++ ws_class ++ "]*([0-9]{1,2})?:?([0-9]{1,2})?:?([0-9]{1,2})?[.:]?([0-9]+)?\\z";

fn intOf(s: ?[]const u8) i128 {
    const v = s orelse return 0;
    var n: i128 = 0;
    for (v) |c| {
        n = n * 10 + (c - '0');
        if (n > 1_000_000_000_000_000) return 1_000_000_000_000_000;
    }
    return n;
}

/// `dayjs(str)` — null is "Invalid Date".
pub fn parseAuto(arena: Allocator, str: []const u8) Allocator.Error!?i64 {
    const ends_z = str.len > 0 and (str[str.len - 1] == 'Z' or str[str.len - 1] == 'z');
    if (!ends_z) {
        var re = switch (try regex.compile(arena, parse_pattern, .{})) {
            .ok => |r| r,
            .err => return parseV8(str),
        };
        defer re.deinit();
        if (re.exec(str, 0)) |m| {
            const year = intOf(m.group(1));
            const mo: i128 = if (m.group(2)) |g| intOf(g) - 1 else 0;
            const d3 = m.group(3) orelse "";
            const day: i128 = if (d3.len == 0) 1 else intOf(d3);
            const ms_s = m.group(7) orelse "0";
            const ms_digits = ms_s[0..@min(ms_s.len, 3)];
            return dateCtor(year, mo, day, intOf(m.group(4)), intOf(m.group(5)), intOf(m.group(6)), intOf(ms_digits));
        }
    }
    return parseV8(str);
}

// ---------------------------------------------------------------------------
// dayjs(str, format, true): customParseFormat in strict mode
// ---------------------------------------------------------------------------

fn isDigit16(c: u16) bool {
    return c >= '0' and c <= '9';
}

fn isSep16(c: u16) bool {
    return switch (c) {
        '-', '_', ':', '/', ',', '(', ')' => true,
        else => js.isJsSpace(c),
    };
}

const Match16 = struct { start: usize, end: usize };

fn findDigits(part: []const u16, min: usize, max: usize) ?Match16 {
    var p: usize = 0;
    while (p < part.len) : (p += 1) {
        var n: usize = 0;
        while (p + n < part.len and n < max and isDigit16(part[p + n])) n += 1;
        if (n >= min) return .{ .start = p, .end = p + n };
    }
    return null;
}

fn findSigned(part: []const u16) ?Match16 {
    var p: usize = 0;
    while (p < part.len) : (p += 1) {
        var q = p;
        if (part[q] == '+' or part[q] == '-') q += 1;
        const d0 = q;
        while (q < part.len and isDigit16(part[q])) q += 1;
        if (q > d0) return .{ .start = p, .end = q };
    }
    return null;
}

fn findOffset(part: []const u16) ?Match16 {
    var p: usize = 0;
    while (p < part.len) : (p += 1) {
        if ((part[p] == '+' or part[p] == '-') and p + 2 < part.len and isDigit16(part[p + 1]) and isDigit16(part[p + 2])) {
            var q = p + 3;
            if (q < part.len and part[q] == ':') q += 1;
            if (q + 1 < part.len and isDigit16(part[q]) and isDigit16(part[q + 1])) q += 2;
            return .{ .start = p, .end = q };
        }
        if (part[p] == 'Z') return .{ .start = p, .end = p + 1 };
    }
    return null;
}

fn findWord(part: []const u16) ?Match16 {
    var p: usize = 0;
    while (p < part.len) : (p += 1) {
        var q = p;
        while (q < part.len and isDigit16(part[q])) q += 1;
        const w0 = q;
        while (q < part.len and !isSep16(part[q]) and !isDigit16(part[q])) q += 1;
        if (q > w0) return .{ .start = p, .end = q };
    }
    return null;
}

fn digitsValue(v: []const u16) f64 {
    var n: f64 = 0;
    for (v) |c| {
        if (!isDigit16(c)) continue;
        n = n * 10 + @as(f64, @floatFromInt(c - '0'));
    }
    return n;
}

const Parsed = struct {
    year: f64 = 0,
    month: f64 = 0,
    day_set: bool = false,
    day: f64 = 0,
    hours: ?f64 = null,
    minutes: f64 = 0,
    seconds: f64 = 0,
    ms: f64 = 0,
    afternoon: ?bool = null,
    week: f64 = 0,
    zone_offset: ?f64 = null,
};

const FmtTok = union(enum) {
    literal: usize, // advances `start` by this many UTF-16 units
    expr: []const u8,
};

fn utf16LenOf(s: []const u8) usize {
    return js.utf16Len(s);
}

fn isExprToken(tok: []const u8) bool {
    const names = [_][]const u8{ "A", "a", "Q", "S", "SS", "SSS", "s", "ss", "m", "mm", "H", "h", "HH", "hh", "D", "DD", "Do", "w", "ww", "M", "MM", "MMM", "MMMM", "Y", "YY", "YYYY", "Z", "ZZ" };
    for (names) |n| if (std.mem.eql(u8, n, tok)) return true;
    return false;
}

/// Tokenise a format string like dayjs's `formatting tokens` regex; unmatched
/// characters are dropped (they do not advance the input position).
fn tokenizeFormat(arena: Allocator, f: []const u8) Allocator.Error![]FmtTok {
    var out: std.ArrayList(FmtTok) = .empty;
    var i: usize = 0;
    while (i < f.len) {
        const c = f[i];
        if (c == '[') {
            var j = i + 1;
            while (j < f.len and f[j] != '[') j += 1;
            var k = j;
            var found: ?usize = null;
            while (k > i + 1) {
                k -= 1;
                if (f[k] == ']') {
                    found = k;
                    break;
                }
            }
            if (found) |close| {
                // token.replace(/^\[|\]$/g, '') leaves the inside
                try out.append(arena, .{ .literal = utf16LenOf(f[i + 1 .. close]) });
                i = close + 1;
                continue;
            }
            i += 1;
            continue;
        }
        const d = js.decodeAt(f, i);
        if (c == '-' or c == '_' or c == ':' or c == '/' or c == '.' or c == ',' or c == '(' or c == ')' or js.isJsSpace(d.cp)) {
            var j = i;
            while (j < f.len) {
                const dd = js.decodeAt(f, j);
                const cc = f[j];
                if (cc == '-' or cc == '_' or cc == ':' or cc == '/' or cc == '.' or cc == ',' or cc == '(' or cc == ')' or js.isJsSpace(dd.cp)) {
                    j += dd.len;
                } else break;
            }
            try out.append(arena, .{ .literal = utf16LenOf(f[i..j]) });
            i = j;
            continue;
        }
        // token alternatives, in the regex's order
        var len: usize = 0;
        switch (c) {
            'A', 'a', 'Q', 'z' => len = 1,
            'Y' => len = if (countRun(f, i, 'Y', 4) == 4) 4 else @min(countRun(f, i, 'Y', 2), 2),
            'w' => len = countRun(f, i, 'w', 2),
            'M' => len = countRun(f, i, 'M', 4),
            'D' => len = if (i + 1 < f.len and f[i + 1] == 'o') 2 else countRun(f, i, 'D', 2),
            'h', 'H', 'm', 's' => len = countRun(f, i, c, 2),
            'S' => len = countRun(f, i, 'S', 3),
            'Z' => len = countRun(f, i, 'Z', 2),
            else => len = 0,
        }
        if (len == 0) {
            // dropped character
            i += d.len;
            continue;
        }
        const tok = f[i .. i + len];
        if (isExprToken(tok)) {
            try out.append(arena, .{ .expr = tok });
        } else {
            // 'z' has no expression: it is kept as a one-character literal
            try out.append(arena, .{ .literal = tok.len });
        }
        i += len;
    }
    return out.items;
}

/// Does the format use a localized-format token (L, LT, ll ...) outside brackets?
/// With the English locale that makes dayjs throw, i.e. the date is invalid.
fn hasLocalizedToken(f: []const u8) bool {
    var i: usize = 0;
    while (i < f.len) {
        if (bracketClose(f, i)) |close| {
            i = close + 1;
            continue;
        }
        if (f[i] == 'L' or f[i] == 'l') return true;
        i += 1;
    }
    return false;
}

fn indexOfSub(hay: []const u16, needle: []const u16) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.mem.eql(u16, hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn toUtf16(arena: Allocator, s: []const u8) Allocator.Error![]u16 {
    var out: std.ArrayList(u16) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (d.cp >= 0x10000) {
            const v = d.cp - 0x10000;
            try out.append(arena, @intCast(0xD800 + (v >> 10)));
            try out.append(arena, @intCast(0xDC00 + (v & 0x3ff)));
        } else try out.append(arena, @intCast(d.cp));
        i += d.len;
    }
    return out.items;
}

fn matchIndexOf(list: []const []const u8, word: []const u16, short: bool) ?i64 {
    var buf: [16]u8 = undefined;
    // Only ASCII words can equal a month name.
    if (word.len > buf.len) return null;
    for (word, 0..) |c, i| {
        if (c >= 0x80) return null;
        buf[i] = @intCast(c);
    }
    const w = buf[0..word.len];
    for (list, 0..) |name, i| {
        const cand = if (short) name[0..3] else name;
        if (std.mem.eql(u8, cand, w)) return @intCast(i + 1);
    }
    return null;
}

/// `dayjs(input, format, true)`; null when invalid. `now_ms` supplies the
/// "current date" dayjs falls back to for missing year/month/day parts.
pub fn parseWithFormat(arena: Allocator, input_str: []const u8, fmt: []const u8, now_ms: i64) Allocator.Error!?i64 {
    if (std.mem.eql(u8, fmt, "x") or std.mem.eql(u8, fmt, "X")) {
        var v = js.stringToNumber(input_str);
        if (fmt[0] == 'X') v *= 1000;
        const t: ?i64 = if (!std.math.isFinite(v) or @abs(v) > @as(f64, @floatFromInt(max_time))) null else @intFromFloat(@trunc(v));
        return strictCheck(arena, t, input_str, fmt);
    }
    if (hasLocalizedToken(fmt)) return null;
    const toks = try tokenizeFormat(arena, fmt);
    // `format.match(re)` is null when nothing matches, and dayjs then throws: invalid.
    if (toks.len == 0) return null;
    var input = try toUtf16(arena, input_str);
    var start: usize = 0;
    var p: Parsed = .{};
    for (toks) |tk| {
        switch (tk) {
            .literal => |n| start += n,
            .expr => |name| {
                const part = if (start <= input.len) input[start..] else input[input.len..];
                const m: ?Match16 = if (std.mem.eql(u8, name, "A") or std.mem.eql(u8, name, "a") or std.mem.eql(u8, name, "Do") or std.mem.eql(u8, name, "MMM") or std.mem.eql(u8, name, "MMMM"))
                    findWord(part)
                else if (std.mem.eql(u8, name, "Q") or std.mem.eql(u8, name, "S"))
                    findDigits(part, 1, 1)
                else if (std.mem.eql(u8, name, "SS") or std.mem.eql(u8, name, "DD") or std.mem.eql(u8, name, "MM") or std.mem.eql(u8, name, "YY") or std.mem.eql(u8, name, "ww"))
                    findDigits(part, 2, 2)
                else if (std.mem.eql(u8, name, "SSS"))
                    findDigits(part, 3, 3)
                else if (std.mem.eql(u8, name, "YYYY"))
                    findDigits(part, 4, 4)
                else if (std.mem.eql(u8, name, "Y"))
                    findSigned(part)
                else if (std.mem.eql(u8, name, "Z") or std.mem.eql(u8, name, "ZZ"))
                    findOffset(part)
                else
                    findDigits(part, 1, 2);
                const mm = m orelse return null;
                const value = part[mm.start..mm.end];
                // parser.call
                if (std.mem.eql(u8, name, "A")) {
                    p.afternoon = std.mem.eql(u16, value, &[_]u16{ 'P', 'M' });
                } else if (std.mem.eql(u8, name, "a")) {
                    p.afternoon = std.mem.eql(u16, value, &[_]u16{ 'p', 'm' });
                } else if (std.mem.eql(u8, name, "Q")) {
                    p.month = (digitsValue(value) - 1) * 3 + 1;
                } else if (std.mem.eql(u8, name, "S")) {
                    p.ms = digitsValue(value) * 100;
                } else if (std.mem.eql(u8, name, "SS")) {
                    p.ms = digitsValue(value) * 10;
                } else if (std.mem.eql(u8, name, "SSS")) {
                    p.ms = digitsValue(value);
                } else if (std.mem.eql(u8, name, "s") or std.mem.eql(u8, name, "ss")) {
                    p.seconds = digitsValue(value);
                } else if (std.mem.eql(u8, name, "m") or std.mem.eql(u8, name, "mm")) {
                    p.minutes = digitsValue(value);
                } else if (std.mem.eql(u8, name, "H") or std.mem.eql(u8, name, "h") or std.mem.eql(u8, name, "HH") or std.mem.eql(u8, name, "hh")) {
                    p.hours = digitsValue(value);
                } else if (std.mem.eql(u8, name, "D") or std.mem.eql(u8, name, "DD")) {
                    p.day = digitsValue(value);
                    p.day_set = true;
                } else if (std.mem.eql(u8, name, "Do")) {
                    // first digit run of the word
                    var a: usize = 0;
                    while (a < value.len and !isDigit16(value[a])) a += 1;
                    if (a >= value.len) return null;
                    var b = a;
                    while (b < value.len and isDigit16(value[b])) b += 1;
                    p.day = digitsValue(value[a..b]);
                    p.day_set = true;
                    var k: i64 = 1;
                    while (k <= 31) : (k += 1) {
                        var tmp: [8]u8 = undefined;
                        const want = std.fmt.bufPrint(&tmp, "{d}{s}", .{ k, ordinalSuffix(k) }) catch unreachable;
                        if (value.len == want.len) {
                            var same = true;
                            for (value, want) |x, y| if (x != y) {
                                same = false;
                                break;
                            };
                            if (same) p.day = @floatFromInt(k);
                        }
                    }
                } else if (std.mem.eql(u8, name, "w") or std.mem.eql(u8, name, "ww")) {
                    p.week = digitsValue(value);
                } else if (std.mem.eql(u8, name, "M") or std.mem.eql(u8, name, "MM")) {
                    p.month = digitsValue(value);
                } else if (std.mem.eql(u8, name, "MMM") or std.mem.eql(u8, name, "MMMM")) {
                    const short = name.len == 3;
                    const idx = matchIndexOf(&month_names, value, short) orelse return null;
                    p.month = @floatFromInt(if (@mod(idx, 12) != 0) @mod(idx, 12) else idx);
                } else if (std.mem.eql(u8, name, "Y")) {
                    var neg = false;
                    var v = value;
                    if (v[0] == '-') {
                        neg = true;
                        v = v[1..];
                    } else if (v[0] == '+') v = v[1..];
                    p.year = digitsValue(v) * (if (neg) @as(f64, -1) else 1);
                } else if (std.mem.eql(u8, name, "YY")) {
                    const n = digitsValue(value);
                    p.year = n + (if (n > 68) @as(f64, 1900) else 2000);
                } else if (std.mem.eql(u8, name, "YYYY")) {
                    p.year = digitsValue(value);
                } else if (std.mem.eql(u8, name, "Z") or std.mem.eql(u8, name, "ZZ")) {
                    p.zone_offset = offsetFromString(value);
                }
                // input = input.replace(value, '')
                if (indexOfSub(input, value)) |at| {
                    const rest = try arena.alloc(u16, input.len - value.len);
                    @memcpy(rest[0..at], input[0..at]);
                    @memcpy(rest[at..], input[at + value.len ..]);
                    input = rest;
                }
            },
        }
    }
    // correctHours
    if (p.afternoon) |aft| {
        if (aft) {
            if (p.hours) |h| {
                if (h < 12) p.hours = h + 12;
            }
        } else if (p.hours) |h| {
            if (h == 12) p.hours = 0;
        }
    }
    const now = fields(now_ms);
    const year_t = p.year != 0;
    const month_t = p.month != 0;
    const d: f64 = if (p.day != 0) p.day else if (!year_t and !month_t) @floatFromInt(now.d) else 1;
    const y: f64 = if (year_t) p.year else @floatFromInt(now.y);
    var mo: f64 = 0;
    if (!(year_t and !month_t)) mo = if (p.month > 0) p.month - 1 else @floatFromInt(now.mo);
    const h = p.hours orelse 0;
    var result: ?i64 = null;
    const lim: f64 = 1e12;
    if (@abs(y) > lim or @abs(mo) > lim or @abs(d) > lim or @abs(h) > lim or @abs(p.minutes) > lim or @abs(p.seconds) > lim) {
        result = null;
    } else if (p.zone_offset) |zo| {
        result = dateCtor(@intFromFloat(y), @intFromFloat(mo), @intFromFloat(d), @intFromFloat(h), @intFromFloat(p.minutes), @intFromFloat(p.seconds), @as(i128, @intFromFloat(p.ms + zo * 60000)));
    } else {
        result = dateCtor(@intFromFloat(y), @intFromFloat(mo), @intFromFloat(d), @intFromFloat(h), @intFromFloat(p.minutes), @intFromFloat(p.seconds), @intFromFloat(p.ms));
        if (p.week != 0) {
            if (result) |t0| {
                result = add(t0, (p.week - @as(f64, @floatFromInt(weekOfYear(t0)))) * 7, .day);
            }
        }
    }
    return strictCheck(arena, result, input_str, fmt);
}

fn offsetFromString(s: []const u16) f64 {
    if (s.len == 1 and s[0] == 'Z') return 0;
    // parts: sign, hh, mm
    var hh: f64 = 0;
    var mm: f64 = 0;
    var digits: [4]u16 = undefined;
    var n: usize = 0;
    for (s[1..]) |c| {
        if (isDigit16(c) and n < 4) {
            digits[n] = c;
            n += 1;
        }
    }
    if (n >= 2) hh = digitsValue(digits[0..2]);
    if (n >= 4) mm = digitsValue(digits[2..4]);
    const minutes = hh * 60 + mm;
    if (minutes == 0) return 0;
    return if (s[0] == '+') -minutes else minutes;
}

fn strictCheck(arena: Allocator, t: ?i64, input: []const u8, fmt: []const u8) Allocator.Error!?i64 {
    if (t == null) return null;
    const formatted = format(arena, t, fmt) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedToken => return null,
    };
    if (!std.mem.eql(u8, formatted, input)) return null;
    return t;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "civil conversions" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 19723), daysFromCivil(2024, 1, 1));
    const c = civilFromDays(19723 + 59);
    try std.testing.expectEqual(@as(u8, 2), c.m);
    try std.testing.expectEqual(@as(u8, 29), c.d);
}

test "dayjs-style add clamps month ends" {
    const t = makeTime(2024, 0, 31, 0, 0, 0, 0).?;
    const r = add(t, 1, .month).?;
    const f = fields(r);
    try std.testing.expectEqual(@as(u8, 1), f.mo);
    try std.testing.expectEqual(@as(u8, 29), f.d);
}

test "v8 parse" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 1736899200000), parseV8("2025-01-15T00:00:00Z"));
    try t.expectEqual(@as(?i64, 1672876800000), parseV8("January 5, 2023"));
    try t.expectEqual(@as(?i64, null), parseV8("hello"));
}
