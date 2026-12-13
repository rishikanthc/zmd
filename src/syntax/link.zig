//! Link syntax shared by the block parser (reference definitions) and the
//! inline parser (inline links, reference lookups): destinations, titles,
//! labels, and the reference map.
//!
//! Leaf content is a list of line segments (container prefixes stripped), so
//! everything here walks a `Cursor` that presents those segments as one string
//! with a virtual `\n` between them. Every scan is bounded — by a closing
//! delimiter, a line end, or an explicit cap — so callers stay linear.

const std = @import("std");
const scan = @import("scan.zig");

/// A line (or part of one) of leaf content: `src[start..end]`. `pad` is the
/// number of virtual spaces before `start` left over from a split tab.
pub const Seg = struct { start: u32, end: u32, pad: u8 = 0 };

pub const Range = struct { start: u32 = 0, end: u32 = 0 };

pub const max_label = 999;
const max_paren_depth = 32;

pub const Cursor = struct {
    src: []const u8,
    segs: []const Seg,
    si: usize,
    pos: usize,

    pub fn at(src: []const u8, segs: []const Seg, si: usize, pos: usize) Cursor {
        return .{ .src = src, .segs = segs, .si = si, .pos = pos };
    }

    /// Current byte, `\n` at a segment boundary, null at the very end.
    pub fn peek(c: *const Cursor) ?u8 {
        if (c.pos < c.segs[c.si].end) return c.src[c.pos];
        if (c.si + 1 < c.segs.len) return '\n';
        return null;
    }

    pub fn advance(c: *Cursor) void {
        if (c.pos < c.segs[c.si].end) {
            c.pos += 1;
        } else if (c.si + 1 < c.segs.len) {
            c.si += 1;
            c.pos = c.segs[c.si].start;
        }
    }

    pub fn atLineEnd(c: *const Cursor) bool {
        return c.pos >= c.segs[c.si].end;
    }

    /// Skip spaces/tabs and at most `max_nl` line breaks. Returns whether
    /// anything was skipped.
    pub fn skipWs(c: *Cursor, max_nl: usize) bool {
        var nl: usize = 0;
        var moved = false;
        while (c.peek()) |ch| {
            if (scan.isSpace(ch)) {
                c.advance();
            } else if (ch == '\n' and nl < max_nl) {
                nl += 1;
                c.advance();
            } else break;
            moved = true;
        }
        return moved;
    }
};

/// Parse a link destination at the cursor. Returns its range (without `<>`).
/// `allow_empty` permits a bare empty destination (inline links: `[a]()`).
pub fn parseDest(c: *Cursor, allow_empty: bool) ?Range {
    const src = c.src;
    const end = c.segs[c.si].end;
    var i = c.pos;
    if (i < end and src[i] == '<') {
        i += 1;
        const s = i;
        while (i < end) : (i += 1) {
            switch (src[i]) {
                '>' => {
                    c.pos = i + 1;
                    return .{ .start = @intCast(s), .end = @intCast(i) };
                },
                '<' => return null,
                '\\' => {
                    if (i + 1 < end and scan.isPunct(src[i + 1])) i += 1;
                },
                else => {},
            }
        }
        return null;
    }
    const s = i;
    var depth: usize = 0;
    while (i < end) : (i += 1) {
        const ch = src[i];
        if (ch <= ' ' or ch == 0x7f) break;
        if (ch == '\\' and i + 1 < end and scan.isPunct(src[i + 1])) {
            i += 1;
        } else if (ch == '(') {
            depth += 1;
            if (depth > max_paren_depth) return null;
        } else if (ch == ')') {
            if (depth == 0) break;
            depth -= 1;
        }
    }
    if (depth != 0) return null;
    if (i == s and !allow_empty) return null;
    c.pos = i;
    return .{ .start = @intCast(s), .end = @intCast(i) };
}

/// Parse a link title (`"…"`, `'…'`, `(…)`) at the cursor; may span lines.
/// Returns the range between the delimiters (absolute offsets).
pub fn parseTitle(c: *Cursor) ?Range {
    const open = c.peek() orelse return null;
    const close: u8 = switch (open) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var k = c.*;
    k.advance();
    const s = k.pos;
    while (k.peek()) |ch| {
        if (ch == close) {
            const e = k.pos;
            k.advance();
            c.* = k;
            return .{ .start = @intCast(s), .end = @intCast(e) };
        }
        if (open == '(' and ch == '(') return null;
        if (ch == '\\') {
            k.advance();
            if (k.peek() == null) return null;
        }
        k.advance();
    }
    return null;
}

/// A link label `[…]` at the cursor (cursor on `[`). Returns the inner range;
/// leaves the cursor after `]`. Labels can't nest brackets and are capped.
pub fn parseLabel(c: *Cursor) ?Range {
    if (c.peek() != '[') return null;
    var k = c.*;
    k.advance();
    const s = k.pos;
    var n: usize = 0;
    var nonblank = false;
    while (k.peek()) |ch| : (n += 1) {
        if (n > max_label) return null;
        switch (ch) {
            ']' => {
                if (!nonblank) return null;
                const e = k.pos;
                k.advance();
                c.* = k;
                return .{ .start = @intCast(s), .end = @intCast(e) };
            },
            '[' => return null,
            '\\' => {
                k.advance();
                nonblank = true;
                if (k.peek() == null) return null;
            },
            else => if (!scan.isWs(ch)) {
                nonblank = true;
            },
        }
        k.advance();
    }
    return null;
}

/// Case-fold and collapse whitespace so equivalent labels compare equal.
/// Raw source bytes between `r` are walked through the segments, so a label
/// wrapped across quoted lines still normalizes to one key.
pub fn normalizeLabel(out: *std.ArrayList(u8), gpa: std.mem.Allocator, src: []const u8, segs: []const Seg, si_in: usize, r: Range) !void {
    out.clearRetainingCapacity();
    var si = si_in;
    var i: usize = r.start;
    var pending_space = false;
    while (i < r.end) {
        if (i >= segs[si].end) {
            if (si + 1 >= segs.len) break;
            si += 1;
            i = segs[si].start;
            pending_space = true;
            continue;
        }
        const ch = src[i];
        if (scan.isWs(ch)) {
            pending_space = true;
            i += 1;
            continue;
        }
        if (pending_space and out.items.len > 0) try out.append(gpa, ' ');
        pending_space = false;
        if (ch < 0x80) {
            try out.append(gpa, std.ascii.toLower(ch));
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const cp = if (i + n <= segs[si].end) scan.decodeUtf8(src[i..][0..n]) else null;
        if (cp) |c| {
            switch (foldCase(c)) {
                .one => |f| {
                    var buf: [4]u8 = undefined;
                    const k = std.unicode.utf8Encode(f, &buf) catch unreachable;
                    try out.appendSlice(gpa, buf[0..k]);
                },
                .ss => try out.appendSlice(gpa, "ss"),
            }
            i += n;
        } else {
            try out.append(gpa, ch);
            i += 1;
        }
    }
}

const Folded = union(enum) { one: u21, ss };

/// Simple Unicode case folding for the scripts labels realistically use:
/// Latin-1, Latin Extended-A, Greek, Cyrillic; `ß`/`ẞ` fold to "ss".
fn foldCase(c: u21) Folded {
    return switch (c) {
        0xDF, 0x1E9E => .ss,
        0xC0...0xD6, 0xD8...0xDE => .{ .one = c + 32 },
        0x100...0x137, 0x14A...0x177 => .{ .one = c | 1 },
        0x139...0x148, 0x179...0x17E => .{ .one = if (c % 2 == 1) c + 1 else c },
        0x391...0x3A1, 0x3A3...0x3AB => .{ .one = c + 32 },
        0x3C2 => .{ .one = 0x3C3 }, // final sigma
        0x410...0x42F => .{ .one = c + 32 },
        0x400...0x40F => .{ .one = c + 80 },
        else => .{ .one = c },
    };
}

pub const Ref = struct { dest: Range, title: Range };

/// First definition of each normalized label wins.
pub const RefMap = struct {
    map: std.StringHashMapUnmanaged(Ref) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) RefMap {
        return .{ .arena = .init(gpa) };
    }
    pub fn deinit(m: *RefMap) void {
        m.arena.deinit();
    }
    pub fn reset(m: *RefMap) void {
        m.map = .empty;
        _ = m.arena.reset(.retain_capacity);
    }
    pub fn put(m: *RefMap, key: []const u8, ref: Ref) !void {
        if (key.len == 0) return;
        const a = m.arena.allocator();
        const gop = try m.map.getOrPut(a, key);
        if (gop.found_existing) return;
        gop.key_ptr.* = try a.dupe(u8, key);
        gop.value_ptr.* = ref;
    }
    pub fn get(m: *const RefMap, key: []const u8) ?Ref {
        return m.map.get(key);
    }
    pub fn count(m: *const RefMap) usize {
        return m.map.count();
    }

    /// An edit moved the text at or past `at` by `delta`: move the ranges of
    /// the definitions there with it.
    pub fn shift(m: *RefMap, at: u32, delta: i64) void {
        var it = m.map.valueIterator();
        while (it.next()) |r| {
            for ([_]*Range{ &r.dest, &r.title }) |x| if (x.start >= at) {
                x.start = @intCast(@as(i64, x.start) + delta);
                x.end = @intCast(@as(i64, x.end) + delta);
            };
        }
    }
};

pub const Def = struct { label: Range, label_si: usize, dest: Range, title: Range, next_seg: usize };

/// A link reference definition starting at segment `si`'s first byte.
/// Definitions always end at a line end; `next_seg` is where content resumes.
pub fn parseDef(src: []const u8, segs: []const Seg, si: usize) ?Def {
    var c = Cursor.at(src, segs, si, segs[si].start);
    const label = parseLabel(&c) orelse return null;
    if (c.peek() != ':') return null;
    c.advance();
    _ = c.skipWs(1);
    const dest = parseDest(&c, false) orelse return null;
    // Without a title the definition must end here.
    const after_dest = c;
    var title: Range = .{};
    const had_ws = c.skipWs(1);
    if (had_ws) {
        if (parseTitle(&c)) |t| {
            _ = c.skipWs(0);
            if (c.atLineEnd()) {
                title = t;
                return .{ .label = label, .label_si = si, .dest = dest, .title = title, .next_seg = c.si + 1 };
            }
        }
    }
    var k = after_dest;
    _ = k.skipWs(0);
    if (!k.atLineEnd()) return null;
    return .{ .label = label, .label_si = si, .dest = dest, .title = .{}, .next_seg = k.si + 1 };
}

/// Inline link tail `(dest "title")` at `pos` (on the `(`). Returns the
/// destination and the offset just past `)`.
pub fn parseInlineTail(src: []const u8, segs: []const Seg, si: usize, pos: usize) ?struct { dest: Range, end: u32, end_si: usize } {
    var c = Cursor.at(src, segs, si, pos);
    if (c.peek() != '(') return null;
    c.advance();
    _ = c.skipWs(1);
    var dest: Range = .{ .start = @intCast(c.pos), .end = @intCast(c.pos) };
    if (c.peek() != ')') {
        dest = parseDest(&c, true) orelse return null;
        if (c.skipWs(1)) {
            if (parseTitle(&c) != null) _ = c.skipWs(1);
        }
    }
    if (c.peek() != ')') return null;
    const end = c.pos + 1;
    return .{ .dest = dest, .end = @intCast(end), .end_si = c.si };
}

/// The title of a link, searched for in `src[from..limit)` (the bytes after a
/// destination). Used by renderers; the AST stores only the destination.
pub fn titleAfter(src: []const u8, from: usize, limit: usize) ?[]const u8 {
    var i = from;
    if (i < limit and src[i] == '>') i += 1;
    while (i < limit and scan.isWs(src[i])) : (i += 1) {}
    if (i >= limit) return null;
    const close: u8 = switch (src[i]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    const s = i + 1;
    var j = s;
    while (j < limit) : (j += 1) {
        if (src[j] == '\\') {
            j += 1;
        } else if (src[j] == close) return src[s..j];
    }
    return null;
}

test "parseDef" {
    const src = "[Foo  Bar]: <http://x> \"t\"\nrest";
    const segs = [_]Seg{ .{ .start = 0, .end = 26 }, .{ .start = 27, .end = 31 } };
    const d = parseDef(src, &segs, 0).?;
    try std.testing.expectEqualStrings("http://x", src[d.dest.start..d.dest.end]);
    try std.testing.expectEqualStrings("t", src[d.title.start..d.title.end]);
    try std.testing.expectEqual(@as(usize, 1), d.next_seg);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try normalizeLabel(&buf, std.testing.allocator, src, &segs, 0, d.label);
    try std.testing.expectEqualStrings("foo bar", buf.items);
}
