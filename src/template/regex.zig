//! Regular expressions via vendored PCRE2 (third_party/pcre2), UTF mode.
//! PCRE2 syntax is a superset of what knap templates use from JavaScript:
//! groups, alternation, classes, lazy quantifiers, lookaround, named groups.

const std = @import("std");
const Allocator = std.mem.Allocator;

extern fn pcre2_compile_8(pattern: [*]const u8, length: usize, options: u32, errorcode: *c_int, erroroffset: *usize, ccontext: ?*anyopaque) ?*anyopaque;
extern fn pcre2_code_free_8(code: ?*anyopaque) void;
extern fn pcre2_match_data_create_from_pattern_8(code: *anyopaque, gcontext: ?*anyopaque) ?*anyopaque;
extern fn pcre2_match_data_free_8(md: ?*anyopaque) void;
extern fn pcre2_match_8(code: *anyopaque, subject: [*]const u8, length: usize, startoffset: usize, options: u32, md: *anyopaque, mcontext: ?*anyopaque) c_int;
extern fn pcre2_get_ovector_pointer_8(md: *anyopaque) [*]usize;
extern fn pcre2_get_error_message_8(code: c_int, buffer: [*]u8, len: usize) c_int;
extern fn pcre2_pattern_info_8(code: *anyopaque, what: u32, where: *anyopaque) c_int;

const CASELESS: u32 = 0x8;
const DOTALL: u32 = 0x20;
const MULTILINE: u32 = 0x400;
const UCP: u32 = 0x20000;
const UTF: u32 = 0x80000;
const MATCH_INVALID_UTF: u32 = 0x04000000;
const ANCHORED: u32 = 0x80000000;
const INFO_CAPTURECOUNT: u32 = 4;
const INFO_NAMECOUNT: u32 = 17;
const INFO_NAMEENTRYSIZE: u32 = 18;
const INFO_NAMETABLE: u32 = 19;

/// JavaScript-style flags (`/pattern/gimsuy`).
pub const Flags = struct {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    sticky: bool = false,

    pub fn parse(s: []const u8) Flags {
        var f: Flags = .{};
        for (s) |c| switch (c) {
            'g' => f.global = true,
            'i' => f.ignore_case = true,
            'm' => f.multiline = true,
            's' => f.dot_all = true,
            'y' => f.sticky = true,
            else => {},
        };
        return f;
    }
};

pub const CompileResult = union(enum) {
    ok: Regex,
    /// Human-readable PCRE2 message.
    err: []const u8,
};

pub const Regex = struct {
    code: *anyopaque,
    data: *anyopaque,
    flags: Flags,
    /// Number of capture groups (not counting group 0).
    groups: u32,

    pub fn deinit(r: *Regex) void {
        pcre2_match_data_free_8(r.data);
        pcre2_code_free_8(r.code);
    }

    /// Byte ranges of group 0..groups; `null` for groups that did not take part.
    pub const Match = struct {
        subject: []const u8,
        ovector: [*]const usize,
        groups: u32,

        pub fn start(m: Match) usize {
            return m.ovector[0];
        }
        pub fn end(m: Match) usize {
            return m.ovector[1];
        }
        pub fn whole(m: Match) []const u8 {
            return m.subject[m.ovector[0]..m.ovector[1]];
        }
        pub fn group(m: Match, i: u32) ?[]const u8 {
            if (i > m.groups) return null;
            const s = m.ovector[2 * i];
            const e = m.ovector[2 * i + 1];
            if (s == std.math.maxInt(usize)) return null;
            return m.subject[s..e];
        }
    };

    /// Find the first match at or after byte offset `from`. The returned
    /// `Match` is valid until the next `exec` on this regex.
    pub fn exec(r: *Regex, subject: []const u8, from: usize) ?Match {
        const opts: u32 = if (r.flags.sticky) ANCHORED else 0;
        // An empty Zig slice has a dangling pointer; give PCRE2 a real one.
        const real: [*]const u8 = if (subject.len == 0) "" else subject.ptr;
        const rc = pcre2_match_8(r.code, real, subject.len, from, opts, r.data, null);
        if (rc < 0) return null;
        return .{ .subject = subject, .ovector = pcre2_get_ovector_pointer_8(r.data), .groups = r.groups };
    }

    /// Name → group number pairs from `(?<name>...)`.
    pub fn namedGroups(r: *const Regex, arena: Allocator) Allocator.Error![]const struct { name: []const u8, index: u32 } {
        var count: u32 = 0;
        var entry_size: u32 = 0;
        var table: [*]const u8 = undefined;
        _ = pcre2_pattern_info_8(r.code, INFO_NAMECOUNT, &count);
        if (count == 0) return &.{};
        _ = pcre2_pattern_info_8(r.code, INFO_NAMEENTRYSIZE, &entry_size);
        _ = pcre2_pattern_info_8(r.code, INFO_NAMETABLE, @ptrCast(&table));
        const Pair = struct { name: []const u8, index: u32 };
        const out = try arena.alloc(Pair, count);
        for (out, 0..) |*p, i| {
            const e = table + i * entry_size;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(e + 2)));
            p.* = .{ .name = try arena.dupe(u8, name), .index = (@as(u32, e[0]) << 8) | e[1] };
        }
        return out;
    }
};

pub fn compile(arena: Allocator, pattern: []const u8, flags: Flags) Allocator.Error!CompileResult {
    var opts: u32 = UTF | UCP | MATCH_INVALID_UTF;
    if (flags.ignore_case) opts |= CASELESS;
    if (flags.multiline) opts |= MULTILINE;
    if (flags.dot_all) opts |= DOTALL;
    var errcode: c_int = 0;
    var erroffset: usize = 0;
    const code = pcre2_compile_8(pattern.ptr, pattern.len, opts, &errcode, &erroffset, null) orelse {
        var buf: [256]u8 = undefined;
        const n = pcre2_get_error_message_8(errcode, &buf, buf.len);
        const msg = if (n > 0) buf[0..@intCast(n)] else "invalid regular expression";
        return .{ .err = try std.fmt.allocPrint(arena, "{s}", .{msg}) };
    };
    const data = pcre2_match_data_create_from_pattern_8(code, null) orelse {
        pcre2_code_free_8(code);
        return error.OutOfMemory;
    };
    var groups: u32 = 0;
    _ = pcre2_pattern_info_8(code, INFO_CAPTURECOUNT, &groups);
    return .{ .ok = .{ .code = code, .data = data, .flags = flags, .groups = groups } };
}

/// Escape regex metacharacters so `s` matches literally.
pub fn escape(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '.', '*', '+', '?', '^', '$', '{', '}', '(', ')', '|', '[', ']', '\\' => try out.append(arena, '\\'),
            else => {},
        }
        try out.append(arena, c);
    }
    return out.items;
}

test "regex basics" {
    const t = std.testing;
    var as = std.heap.ArenaAllocator.init(t.allocator);
    defer as.deinit();
    const a = as.allocator();
    var re = switch (try compile(a, "(\\d+)-(\\d+)", .{})) {
        .ok => |r| r,
        .err => |m| {
            std.debug.print("{s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    defer re.deinit();
    const m = re.exec("ab 12-34 cd", 0).?;
    try t.expectEqualStrings("12-34", m.whole());
    try t.expectEqualStrings("12", m.group(1).?);
    try t.expectEqualStrings("34", m.group(2).?);
    try t.expectEqual(@as(usize, 3), m.start());

    var ci = switch (try compile(a, "héllo", .{ .ignore_case = true })) {
        .ok => |r| r,
        .err => return error.TestUnexpectedResult,
    };
    defer ci.deinit();
    try t.expect(ci.exec("say HÉLLO", 0) != null);

    switch (try compile(a, "(unclosed", .{})) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try t.expect(msg.len > 0),
    }
}
