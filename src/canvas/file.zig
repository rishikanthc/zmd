//! A canvas as a Markdown file (docs/canvas.md):
//!
//!   ---
//!   title: kept as written
//!   canvas: jc1.…                 the layout (format.zig)
//!   ---
//!   # Alpha                       ← node a1: range [0, 20)
//!   First node.
//!
//!   # Beta                        ← node b2
//!   …
//!
//! `load` splits the file, decodes the layout and slices each text node's
//! Markdown out of the body. `save` writes the body (text nodes in reading
//! order, joined so each stays a separate block in any Markdown reader),
//! fills in the ranges and the body hash, and writes the `canvas:` key into
//! the frontmatter, leaving every other line of it as it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("format.zig");
const Parser = @import("../parser.zig").Parser;
const node_mod = @import("../node.zig");
const Node = node_mod.Node;
const Options = node_mod.Options;
const none = node_mod.none;
const scan = @import("../syntax/scan.zig");

pub const Error = format.Error || error{
    /// The body isn't the one the layout was written for (it was edited
    /// outside a canvas editor). `LoadOptions.check_hash = false` skips this.
    CanvasStale,
    InputTooLarge,
};

pub const Span = struct {
    start: usize,
    end: usize,
    pub fn of(s: Span, src: []const u8) []const u8 {
        return src[s.start..s.end];
    }
};

/// Where things are in a file.
pub const Split = struct {
    /// The frontmatter block: from the opening `---` through the line break
    /// after the closing `---`/`...` line. null when the file has none.
    frontmatter: ?Span = null,
    /// Start of the closing delimiter line (where a new key goes).
    close: usize = 0,
    /// Where the body starts: the end of the frontmatter, or 0.
    body_start: usize = 0,
    /// The `canvas:` key's lines, through the line break after the last.
    key: ?Span = null,
    /// The key's value as written (after `canvas:`, continuation lines
    /// included); `cleanValue` reduces it to the bare `jc1.…` string.
    value: []const u8 = "",
};

/// Find the frontmatter (zmd's rule: a first line of `---`, closed by a
/// `---` or `...` line) and the top-level `canvas:` key in it.
pub fn split(file: []const u8) Split {
    var s: Split = .{};
    if (!std.mem.startsWith(u8, file, "---")) return s;
    const first_end = scan.lineEnd(file, 0);
    if (!scan.isBlank(file, 3, first_end)) return s;
    var pos = scan.nextLine(file, first_end);
    while (pos < file.len) {
        const e = scan.lineEnd(file, pos);
        const line = file[pos..e];
        if ((std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "...")) and scan.isBlank(file, pos + 3, e)) {
            s.close = pos;
            s.body_start = scan.nextLine(file, e);
            s.frontmatter = .{ .start = 0, .end = s.body_start };
            break;
        }
        pos = scan.nextLine(file, e);
    }
    const fm = s.frontmatter orelse return s;
    _ = fm;
    pos = scan.nextLine(file, first_end);
    while (pos < s.close) {
        const e = scan.lineEnd(file, pos);
        const line = file[pos..e];
        if (std.mem.startsWith(u8, line, "canvas:") and (line.len == 7 or line[7] == ' ' or line[7] == '\t')) {
            // continuation: following lines that are indented or blank
            var end = scan.nextLine(file, e);
            var last = end;
            while (end < s.close) {
                const le = scan.lineEnd(file, end);
                if (scan.isBlank(file, end, le)) {
                    end = scan.nextLine(file, le);
                    continue;
                }
                if (file[end] != ' ' and file[end] != '\t') break;
                end = scan.nextLine(file, le);
                last = end;
            }
            s.key = .{ .start = pos, .end = last };
            s.value = file[pos + 7 .. last];
            return s;
        }
        pos = scan.nextLine(file, e);
    }
    return s;
}

/// A `canvas:` value as written → the bare `jc1.…` string: whitespace,
/// quotes, a leading block indicator (`|`, `>-`, …) and `#` comments go
/// (none of them can occur in base64url).
pub fn cleanValue(a: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, raw.len);
    var i: usize = 0;
    const t = std.mem.trimStart(u8, raw, " \t");
    if (t.len > 0 and (t[0] == '|' or t[0] == '>')) {
        i = raw.len - t.len + 1;
        while (i < raw.len and (raw[i] == '-' or raw[i] == '+' or std.ascii.isDigit(raw[i]))) i += 1;
    }
    while (i < raw.len) : (i += 1) switch (raw[i]) {
        ' ', '\t', '\n', '\r', '"', '\'' => {},
        '#' => while (i + 1 < raw.len and raw[i + 1] != '\n' and raw[i + 1] != '\r') {
            i += 1;
        },
        else => |c| out.appendAssumeCapacity(c),
    };
    return out.items;
}

// ------------------------------------------------------------------ load

pub const LoadOptions = struct {
    /// Refuse a body whose hash differs from the one in the layout.
    check_hash: bool = true,
    max_payload: usize = format.default_max_payload,
};

pub const Loaded = struct {
    /// null when the file has no `canvas:` key (plain Markdown).
    canvas: ?format.Canvas,
    body: []const u8,
    split: Split,
};

/// A file → its canvas, text nodes' `text` sliced from the body (no copy:
/// slices of `file`).
pub fn load(a: Allocator, file: []const u8, opts: LoadOptions, diag: *format.Diagnostic) Error!Loaded {
    const s = split(file);
    const body = file[s.body_start..];
    var out: Loaded = .{ .canvas = null, .body = body, .split = s };
    if (s.key == null) return out;
    const c = try format.decode(a, try cleanValue(a, s.value), .{ .max_payload = opts.max_payload }, diag);
    if (opts.check_hash) if (c.hash) |h| {
        if (!std.mem.eql(u8, &h, &format.bodyHash(body))) {
            diag.msg = "the body changed since the canvas layout was written";
            return error.CanvasStale;
        }
    };
    // ranges: inside the body, on UTF-8 boundaries, disjoint
    var spans: std.ArrayList(format.Range) = .empty;
    for (c.nodes) |*n| {
        const r = n.range orelse continue;
        if (r.end() > body.len) return failf(a, diag, "node \"{s}\": range [{d}, {d}) is past the end of the body ({d} bytes)", .{ n.id, r.start, r.end(), body.len });
        const e: usize = @intCast(r.end());
        if (isCont(body, r.start) or isCont(body, e)) return failf(a, diag, "node \"{s}\": range splits a UTF-8 character", .{n.id});
        n.text = body[r.start..e];
        try spans.append(a, r);
    }
    std.mem.sort(format.Range, spans.items, {}, struct {
        fn lt(_: void, x: format.Range, y: format.Range) bool {
            return x.start < y.start or (x.start == y.start and x.len < y.len);
        }
    }.lt);
    for (spans.items[0..spans.items.len -| 1], spans.items[@min(1, spans.items.len)..]) |x, y| {
        if (x.end() > y.start) return failf(a, diag, "text node ranges overlap at byte {d}", .{y.start});
    }
    out.canvas = c;
    return out;
}

fn isCont(s: []const u8, i: usize) bool {
    return i < s.len and s[i] & 0xC0 == 0x80;
}

fn failf(a: Allocator, diag: *format.Diagnostic, comptime fmt: []const u8, args: anytype) Error {
    diag.msg = std.fmt.allocPrint(a, fmt, args) catch return error.OutOfMemory;
    return error.InvalidCanvas;
}

// ------------------------------------------------------------------ save

pub const SaveOptions = struct {
    /// The file being overwritten: its frontmatter is kept, line for line,
    /// except the `canvas:` key. Its body is not read.
    file: ?[]const u8 = null,
    /// Text nodes' order in the body, as node indices. Text nodes not
    /// listed follow in reading order; other indices are ignored. Default:
    /// reading order (top to bottom, then left to right).
    order: ?[]const u32 = null,
    /// The dialect the join is checked against (frontmatter always off).
    parse: Options = .all,
    /// Wrap the value in a `|-` block at this many characters; 0 = one line.
    wrap: u32 = 0,
};

pub const Saved = struct {
    bytes: []u8,
    /// Where the body starts in `bytes`.
    body_start: usize,
    /// Text nodes (indices) whose Markdown still runs into a neighbor's in
    /// the joined body, so other readers may show them merged. zmd itself
    /// reads every node on its own, so nothing is lost; usually empty.
    not_portable: []u32,
};

/// Write the canvas as a file. Sets each text node's `range` and the
/// canvas `hash` to match what was written. A text node's Markdown is its
/// `text` (null = empty).
pub fn save(a: Allocator, c: *format.Canvas, opts: SaveOptions, diag: *format.Diagnostic) Error!Saved {
    try format.validate(a, c, diag);
    const order = try bodyOrder(a, c, opts.order);
    var popts = opts.parse;
    popts.frontmatter = false;
    var j: Joiner = .{ .a = a, .parser = .init(a), .opts = popts };
    defer j.parser.deinit();

    const n = order.len;
    const texts = try a.alloc([]const u8, n);
    const counts = try a.alloc(usize, n);
    const closers = try a.alloc([]const u8, n);
    for (order, 0..) |ni, k| {
        texts[k] = c.nodes[ni].text orelse "";
        const blocks = try j.blocks(texts[k]);
        counts[k] = blocks.len;
        closers[k] = try closer(a, texts[k], j.nodes.items);
    }

    // each joint: the lightest separator that keeps both sides intact
    const levels = try a.alloc(u2, n);
    @memset(levels, 0);
    for (1..@max(n, 1)) |k| {
        const cl = closers[k - 1];
        var chosen: ?u2 = null;
        for ([_]u2{ 0, 1, 2, 3 }) |lv| {
            if (lv >= 2 and cl.len == 0) break;
            const sep = try separator(a, texts[k - 1], cl, lv);
            if (try j.pairOk(texts[k - 1], sep, texts[k], counts[k - 1], counts[k])) {
                chosen = lv;
                break;
            }
        }
        levels[k] = chosen orelse strongest(cl);
    }

    // the whole body: a joint that still fails (a whitespace-only node
    // between two lists, say) gets the strongest separator
    var body: std.ArrayList(u8) = .empty;
    const starts = try a.alloc(usize, n);
    var bad: std.ArrayList(u32) = .empty;
    while (true) {
        body.clearRetainingCapacity();
        for (0..n) |k| {
            if (k > 0) try body.appendSlice(a, try separator(a, texts[k - 1], closers[k - 1], levels[k]));
            starts[k] = body.items.len;
            try body.appendSlice(a, texts[k]);
        }
        if (n > 0 and !endsWithBreak(body.items)) try body.append(a, '\n');
        bad.clearRetainingCapacity();
        try j.check(body.items, starts, texts, counts, &bad);
        var escalated = false;
        for (bad.items) |k| if (k > 0 and levels[k] < strongest(closers[k - 1])) {
            levels[k] = strongest(closers[k - 1]);
            escalated = true;
            break;
        };
        if (!escalated) break;
    }

    for (order, 0..) |ni, k| {
        if (body.items.len >= std.math.maxInt(u32)) return error.InputTooLarge;
        c.nodes[ni].range = .{ .start = @intCast(starts[k]), .len = @intCast(texts[k].len) };
        c.nodes[ni].text = body.items[starts[k]..][0..texts[k].len];
    }
    c.hash = format.bodyHash(body.items);
    const value = try format.encode(a, c);

    var out: std.ArrayList(u8) = .empty;
    const key = try keyLines(a, value, opts.wrap);
    const old: ?[]const u8 = opts.file;
    const s: Split = if (old) |f| split(f) else .{};
    if (s.frontmatter) |fm| {
        const f = old.?;
        if (s.key) |k| {
            try out.appendSlice(a, f[fm.start..k.start]);
            try out.appendSlice(a, key);
            try out.appendSlice(a, f[k.end..fm.end]);
        } else {
            try out.appendSlice(a, f[fm.start..s.close]);
            try out.appendSlice(a, key);
            try out.appendSlice(a, f[s.close..fm.end]);
        }
        if (!endsWithBreak(out.items)) try out.append(a, '\n');
    } else {
        try out.appendSlice(a, "---\n");
        try out.appendSlice(a, key);
        try out.appendSlice(a, "---\n");
    }
    const body_start = out.items.len;
    try out.appendSlice(a, body.items);
    for (order, 0..) |ni, k| c.nodes[ni].text = out.items[body_start + starts[k] ..][0..texts[k].len];

    // map body positions of failing joints back to node indices
    const np = try a.alloc(u32, bad.items.len);
    for (bad.items, 0..) |k, i| np[i] = order[k];
    return .{ .bytes = out.items, .body_start = body_start, .not_portable = np };
}

fn strongest(close: []const u8) u2 {
    return if (close.len == 0) 1 else 3;
}

/// `canvas: VALUE\n`, or a `|-` block wrapped at `wrap` characters.
fn keyLines(a: Allocator, value: []const u8, wrap: u32) ![]u8 {
    if (wrap == 0 or value.len <= wrap) return std.fmt.allocPrint(a, "canvas: {s}\n", .{value});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "canvas: |-\n");
    var i: usize = 0;
    while (i < value.len) : (i += wrap) {
        try out.appendSlice(a, "  ");
        try out.appendSlice(a, value[i..@min(value.len, i + wrap)]);
        try out.append(a, '\n');
    }
    return out.items;
}

/// Text node indices in body order.
fn bodyOrder(a: Allocator, c: *const format.Canvas, given: ?[]const u32) ![]u32 {
    const seen = try a.alloc(bool, c.nodes.len);
    @memset(seen, false);
    var out: std.ArrayList(u32) = .empty;
    if (given) |g| for (g) |i| {
        if (i >= c.nodes.len or seen[i] or c.nodes[i].type != .text) continue;
        seen[i] = true;
        try out.append(a, i);
    };
    const rest_start = out.items.len;
    for (c.nodes, 0..) |nd, i| if (nd.type == .text and !seen[i]) try out.append(a, @intCast(i));
    const Ctx = struct {
        nodes: []const format.Node,
        fn lt(ctx: @This(), x: u32, y: u32) bool {
            const p = ctx.nodes[x];
            const q = ctx.nodes[y];
            if (p.y != q.y) return p.y < q.y;
            if (p.x != q.x) return p.x < q.x;
            return x < y;
        }
    };
    std.mem.sort(u32, out.items[rest_start..], Ctx{ .nodes = c.nodes }, Ctx.lt);
    return out.items;
}

fn endsWithBreak(s: []const u8) bool {
    return s.len > 0 and (s[s.len - 1] == '\n' or s[s.len - 1] == '\r');
}

/// Line breaks ending `s` (\r\n counts once), up to 2.
fn trailingBreaks(s: []const u8) u2 {
    var i = s.len;
    var n: u2 = 0;
    while (i > 0 and n < 2) {
        if (s[i - 1] == '\n') {
            i -= 1;
            if (i > 0 and s[i - 1] == '\r') i -= 1;
        } else if (s[i - 1] == '\r') {
            i -= 1;
        } else break;
        n += 1;
    }
    return n;
}

const breaker = "<!-- -->\n\n";

/// What goes between `prev` and the next node. Level bit 0: a breaker (an
/// empty HTML comment block, which ends a list, an indented code block or a
/// footnote the next node would otherwise continue); bit 1: `prev`'s
/// closer (the fences it leaves open). Always at least one blank line.
fn separator(a: Allocator, prev: []const u8, close: []const u8, level: u2) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const tb = trailingBreaks(prev);
    if (level & 2 != 0 and close.len > 0) {
        if (tb == 0 and prev.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, close);
        try out.append(a, '\n');
    } else if (prev.len > 0) {
        try out.appendNTimes(a, '\n', 2 - @as(usize, tb));
    }
    if (level & 1 != 0) try out.appendSlice(a, breaker);
    return out.items;
}

/// The lines that close the fenced constructs `text` leaves open at its
/// end, innermost first: a code fence, `$$`/`\]`, an HTML block's end
/// marker, `:::` for each open div. Empty when nothing reaches the end.
/// (Only top-level and div-nested constructs matter: anything inside a
/// list item or quote ends at the separator's unindented blank line.)
fn closer(a: Allocator, text: []const u8, nodes: []const Node) ![]const u8 {
    var stack: std.ArrayList([]const u8) = .empty;
    var i = lastChild(nodes, 0) orelse return "";
    while (true) {
        const nd = nodes[i];
        const opener = std.mem.trimStart(u8, text[nd.outer_off..scan.lineEnd(text, nd.outer_off)], " ");
        switch (nd.kind) {
            .div => {
                try stack.append(a, run(opener, ':'));
                i = lastChild(nodes, i) orelse break;
                continue;
            },
            .code_block => if (nd.flags & node_mod.code_fenced != 0 and opener.len > 0) try stack.append(a, run(opener, opener[0])),
            .math_block => try stack.append(a, if (std.mem.startsWith(u8, opener, "\\[")) "\\]" else "$$"),
            .html_block => switch (nd.flags) {
                1 => {
                    var k: usize = 1;
                    while (k < opener.len and std.ascii.isAlphabetic(opener[k])) k += 1;
                    try stack.append(a, try std.fmt.allocPrint(a, "</{s}>", .{opener[1..k]}));
                },
                2 => try stack.append(a, "-->"),
                3 => try stack.append(a, "?>"),
                4 => try stack.append(a, ">"),
                5 => try stack.append(a, "]]>"),
                else => {},
            },
            else => {},
        }
        break;
    }
    var out: std.ArrayList(u8) = .empty;
    var k = stack.items.len;
    while (k > 0) {
        k -= 1;
        try out.appendSlice(a, stack.items[k]);
        try out.append(a, '\n');
    }
    return out.items;
}

/// The leading run of `c` in `s` (a fence).
fn run(s: []const u8, c: u8) []const u8 {
    var k: usize = 0;
    while (k < s.len and s[k] == c) k += 1;
    return s[0..k];
}

fn lastChild(nodes: []const Node, i: usize) ?usize {
    if (i + 1 >= nodes.len or nodes[i + 1].parent != i) return null;
    var k: usize = i + 1;
    while (nodes[k].next != none) k = nodes[k].next;
    return if (nodes[k].kind.isBlock()) k else null;
}

/// Parses for the portability check: top-level block spans.
const Joiner = struct {
    a: Allocator,
    parser: Parser,
    opts: Options,
    nodes: std.ArrayList(Node) = .empty,
    spans: std.ArrayList(Span) = .empty,

    fn blocks(j: *Joiner, src: []const u8) ![]const Span {
        j.parser.parse(src, j.opts, &j.nodes) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InputTooLarge => error.InputTooLarge,
        };
        j.spans.clearRetainingCapacity();
        const ns = j.nodes.items;
        var i: u32 = if (ns.len > 1 and ns[1].parent == 0) 1 else none;
        while (i != none) : (i = ns[i].next) {
            try j.spans.append(j.a, .{ .start = ns[i].outer_off, .end = @as(usize, ns[i].outer_off) + ns[i].outer_len });
        }
        return j.spans.items;
    }

    /// `prev ++ sep ++ next` parses as prev's blocks, then sep's, then
    /// next's: the same number on each side, none spanning into `next`.
    fn pairOk(j: *Joiner, prev: []const u8, sep: []const u8, next: []const u8, n_prev: usize, n_next: usize) !bool {
        const s = try std.mem.concat(j.a, u8, &.{ prev, sep, next });
        defer j.a.free(s);
        const b0 = prev.len + sep.len;
        var cp: usize = 0;
        var cn: usize = 0;
        for (try j.blocks(s)) |sp| {
            if (sp.start < b0 and sp.end > b0) return false;
            if (sp.start < prev.len) cp += 1;
            if (sp.start >= b0) cn += 1;
        }
        return cp == n_prev and cn == n_next;
    }

    /// The joined body: each node's span holds exactly its own blocks and
    /// no block runs into it. Failing nodes (body positions) → `bad`.
    fn check(j: *Joiner, body: []const u8, starts: []const usize, texts: []const []const u8, counts: []const usize, bad: *std.ArrayList(u32)) !void {
        const spans = try j.blocks(body);
        var b: usize = 0;
        for (starts, texts, counts, 0..) |s, t, want, k| {
            const e = s + t.len;
            var crossed = false;
            while (b < spans.len and spans[b].start < s) : (b += 1) {
                if (spans[b].end > s) crossed = true;
            }
            var got: usize = 0;
            var q = b;
            while (q < spans.len and spans[q].start < e) : (q += 1) got += 1;
            if (crossed or got != want) try bad.append(j.a, @intCast(k));
        }
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn testCanvas(a: Allocator, texts: []const []const u8) !format.Canvas {
    const nodes = try a.alloc(format.Node, texts.len);
    for (texts, 0..) |t, i| nodes[i] = .{
        .id = try std.fmt.allocPrint(a, "n{d}", .{i}),
        .x = @floatFromInt(i * 400),
        .y = 0,
        .width = 320,
        .height = 180,
        .text = t,
    };
    return .{ .nodes = nodes };
}

fn expectRoundTrip(a: Allocator, texts: []const []const u8) !Saved {
    var c = try testCanvas(a, texts);
    var diag: format.Diagnostic = .{};
    const saved = try save(a, &c, .{}, &diag);
    const l = try load(a, saved.bytes, .{}, &diag);
    const lc = l.canvas.?;
    try testing.expectEqual(texts.len, lc.nodes.len);
    for (texts, lc.nodes) |t, n| try testing.expectEqualStrings(t, n.text.?);
    return saved;
}

test "canvas file: save, load" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try expectRoundTrip(a, &.{ "# Alpha\n\nFirst node.", "## Beta\n\nSecond node.\n", "", "é 📝" });
    try testing.expect(std.mem.startsWith(u8, saved.bytes, "---\ncanvas: jc1."));
    const body = saved.bytes[saved.body_start..];
    try testing.expectEqualStrings("# Alpha\n\nFirst node.\n\n## Beta\n\nSecond node.\n\né 📝\n", body);
    try testing.expectEqual(@as(usize, 0), saved.not_portable.len);
}

test "canvas file: the join keeps nodes apart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { texts: []const []const u8, has: []const u8 }{
        // two lists would merge into one
        .{ .texts = &.{ "- a\n- b", "- c" }, .has = "- b\n\n<!-- -->\n\n- c" },
        // an indented paragraph would continue the list item
        .{ .texts = &.{ "1. a", "    more" }, .has = "<!-- -->" },
        // indented code blocks would merge
        .{ .texts = &.{ "    code1", "    code2" }, .has = "<!-- -->" },
        // an open fence would swallow what follows
        .{ .texts = &.{ "````py\nx = 1", "after" }, .has = "x = 1\n````\n\nafter" },
        .{ .texts = &.{ "~~~\nx", "y" }, .has = "x\n~~~\n" },
        // an open math block
        .{ .texts = &.{ "$$\nx^2", "after" }, .has = "x^2\n$$\n" },
        // an open HTML comment
        .{ .texts = &.{ "<!-- note", "after" }, .has = "<!-- note\n\n<!-- -->\n\nafter" }, // the breaker's --> ends it
        .{ .texts = &.{ "<pre>\ncode", "after" }, .has = "code\n</pre>\n" },
        // footnote continuation
        .{ .texts = &.{ "[^1]: note", "    more" }, .has = "<!-- -->" },
        // a whitespace-only node between two lists
        .{ .texts = &.{ "- a", "   ", "- b" }, .has = "<!-- -->" },
        // nothing needed
        .{ .texts = &.{ "para one", "para two" }, .has = "para one\n\npara two\n" },
        .{ .texts = &.{ "```\nclosed\n```", "after" }, .has = "```\n\nafter" },
    };
    for (cases) |cs| {
        const saved = try expectRoundTrip(a, cs.texts);
        const body = saved.bytes[saved.body_start..];
        if (std.mem.indexOf(u8, body, cs.has) == null) {
            std.debug.print("body <<{s}>> lacks <<{s}>>\n", .{ body, cs.has });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(usize, 0), saved.not_portable.len);
    }
    // a closed fence gets no extra closer
    const s2 = try expectRoundTrip(a, &.{ "```\nclosed\n```", "after" });
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s2.bytes[s2.body_start..], "```"));
}

test "canvas file: open divs are closed innermost first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try testCanvas(a, &.{ "::: outer\n:::: inner\n```\ncode", "after" });
    var diag: format.Diagnostic = .{};
    const saved = try save(a, &c, .{ .parse = .docma }, &diag);
    const body = saved.bytes[saved.body_start..];
    try testing.expect(std.mem.indexOf(u8, body, "code\n```\n::::\n:::\n") != null);
    try testing.expectEqual(@as(usize, 0), saved.not_portable.len);
}

test "canvas file: frontmatter kept, key replaced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: format.Diagnostic = .{};
    var c = try testCanvas(a, &.{"hello"});
    const old = "---\ntitle: Kept  # comment\ntags: [a, b]\n---\nold body\n";
    const s1 = try save(a, &c, .{ .file = old }, &diag);
    try testing.expect(std.mem.startsWith(u8, s1.bytes, "---\ntitle: Kept  # comment\ntags: [a, b]\ncanvas: jc1."));
    try testing.expect(std.mem.endsWith(u8, s1.bytes, "---\nhello\n"));
    // saving over that file replaces the key in place, wrapped this time
    c.nodes[0].x = 77;
    const s2 = try save(a, &c, .{ .file = s1.bytes, .wrap = 20 }, &diag);
    try testing.expect(std.mem.startsWith(u8, s2.bytes, "---\ntitle: Kept  # comment\ntags: [a, b]\ncanvas: |-\n  jc1."));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s2.bytes, "canvas:"));
    const l = try load(a, s2.bytes, .{}, &diag);
    try testing.expectEqual(@as(f64, 77), l.canvas.?.nodes[0].x);
    try testing.expectEqualStrings("hello", l.canvas.?.nodes[0].text.?);
    // and back to one line, wrapped value replaced whole
    const s3 = try save(a, &c, .{ .file = s2.bytes }, &diag);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, s3.bytes[0..s3.body_start], "\n"));
}

test "canvas file: split and clean" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(split("no frontmatter").frontmatter == null);
    try testing.expect(split("---\nunterminated").frontmatter == null);
    const s = split("---\na: 1\ncanvas: \"jc1.AB\" # c\nb: 2\n...\nbody");
    try testing.expectEqualStrings("body", "---\na: 1\ncanvas: \"jc1.AB\" # c\nb: 2\n...\nbody"[s.body_start..]);
    try testing.expectEqualStrings("jc1.AB", try cleanValue(a, s.value));
    const w = split("---\ncanvas: >-\n  jc1.A\n\n  B-_\nnext: 1\n---\n");
    try testing.expectEqualStrings("jc1.AB-_", try cleanValue(a, w.value));
    try testing.expect(split("---\ncanvasx: 1\n---\n").key == null);
    try testing.expect(split("---\n canvas: 1\n---\n").key == null);
}

test "canvas file: load checks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: format.Diagnostic = .{};
    // plain Markdown: no canvas
    try testing.expect((try load(a, "# hi\n", .{}, &diag)).canvas == null);
    var c = try testCanvas(a, &.{ "one", "two" });
    const saved = try save(a, &c, .{}, &diag);
    // a changed body is stale (unless asked not to check)
    const edited = try std.mem.concat(a, u8, &.{ saved.bytes, "x" });
    try testing.expectError(error.CanvasStale, load(a, edited, .{}, &diag));
    _ = try load(a, edited, .{ .check_hash = false }, &diag);
    // overlapping / out-of-range ranges
    var bad = try testCanvas(a, &.{ "one", "two" });
    bad.nodes[0].range = .{ .start = 0, .len = 3 };
    bad.nodes[1].range = .{ .start = 2, .len = 3 };
    var file = try std.mem.concat(a, u8, &.{ "---\ncanvas: ", try format.encode(a, &bad), "\n---\none\n\ntwo\n" });
    try testing.expectError(error.InvalidCanvas, load(a, file, .{}, &diag));
    bad.nodes[1].range = .{ .start = 5, .len = 30 };
    file = try std.mem.concat(a, u8, &.{ "---\ncanvas: ", try format.encode(a, &bad), "\n---\none\n\ntwo\n" });
    try testing.expectError(error.InvalidCanvas, load(a, file, .{}, &diag));
}

test "canvas file: body order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: format.Diagnostic = .{};
    var c = try testCanvas(a, &.{ "A", "B", "C" });
    c.nodes[0].y = 500; // A is lowest
    const s1 = try save(a, &c, .{}, &diag);
    try testing.expectEqualStrings("B\n\nC\n\nA\n", s1.bytes[s1.body_start..]);
    const s2 = try save(a, &c, .{ .order = &.{ 2, 0 } }, &diag);
    try testing.expectEqualStrings("C\n\nA\n\nB\n", s2.bytes[s2.body_start..]);
    // z-order (node order) is untouched
    try testing.expectEqualStrings("n0", c.nodes[0].id);
}
