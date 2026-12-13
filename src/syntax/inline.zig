//! Inline parsing: phase 2, run per leaf block over its line segments.
//!
//! Three linear passes, the same shape as md4c:
//!   scan     walk the bytes once, skipping plain text via a lookup table, and
//!            record *marks*: emphasis delimiter runs, brackets, and atoms that
//!            resolve on the spot (code spans, math, autolinks, escapes,
//!            entities, line breaks).
//!   resolve  match brackets into links (bracket stack) and delimiters into
//!            emphasis (CommonMark's delimiter algorithm with openers_bottom),
//!            producing open/close/atom *events*.
//!   emit     sort events by position and write nodes, filling the gaps with
//!            text.
//!
//! Nothing searches ahead for a closer. Code spans and `$` math pair with a
//! precomputed "next run of this length" table; `\(…\)` uses a monotone
//! cursor; every other look-ahead stops at a delimiter or the line end. That
//! is what makes `*a *a *a…`, `[[[[…`, and `[a](` repeated linear.

const std = @import("std");
const scan = @import("scan.zig");
const link = @import("link.zig");
const node = @import("../node.zig");
const entities = @import("entities.zig");
const rawhtml = @import("rawhtml.zig");
const attrs = @import("attrs.zig");
const Builder = @import("builder.zig").Builder;

const Kind = node.Kind;
const Seg = link.Seg;
const Range = link.Range;
const Allocator = std.mem.Allocator;
const none = node.none;

const MarkTag = enum(u8) { delim, open, image, close, atom };

const Mark = struct {
    tag: MarkTag,
    ch: u8 = 0,
    can_open: bool = false,
    can_close: bool = false,
    pos: u32,
    end: u32,
    si: u32 = 0,
    kind: Kind = .text,
    flags: u16 = 0,
    c0: u32 = 0,
    c1: u32 = 0,
    a0: u32 = 0,
    a1: u32 = 0,
};

const EvTag = enum(u8) { open, close, atom };

const Event = struct {
    pos: u32,
    end: u32 = 0,
    tag: EvTag,
    kind: Kind = .text,
    flags: u16 = 0,
    c0: u32 = 0,
    c1: u32 = 0,
    a0: u32 = 0,
    a1: u32 = 0,

    fn lessThan(_: void, a: Event, b: Event) bool {
        return a.pos < b.pos;
    }
};

const Delim = struct {
    ch: u8,
    can_open: bool,
    can_close: bool,
    start: u32,
    end: u32,
    orig: u32,
    prev: u32,
    next: u32,
};

const Bracket = struct { pos: u32, si: u32, image: bool, bottom: u32 };

const Run = struct { pos: u32, len: u32, can_close: bool = false };

/// Finds successive occurrences of a 2-byte needle with amortized O(n) total
/// work, given queries with non-decreasing start positions.
const NextFinder = struct {
    needle: *const [2]u8,
    found: usize = 0,
    valid: bool = false,

    fn find(f: *NextFinder, src: []const u8, from: usize, limit: usize) ?usize {
        if (!f.valid or f.found < from) {
            f.found = std.mem.indexOfPos(u8, src[0..limit], from, f.needle) orelse limit;
            f.valid = true;
        }
        return if (f.found < limit) f.found else null;
    }
};

pub const Parser = struct {
    gpa: Allocator,
    src: []const u8 = "",
    opts: node.Options = .{},
    refs: *const link.RefMap,
    special: [256]bool = undefined,

    marks: std.ArrayList(Mark) = .empty,
    events: std.ArrayList(Event) = .empty,
    delims: std.ArrayList(Delim) = .empty,
    brackets: std.ArrayList(Bracket) = .empty,
    ticks: std.ArrayList(Run) = .empty,
    tick_next: std.ArrayList([2]u32) = .empty,
    dollars: std.ArrayList(Run) = .empty,
    dollar_next: std.ArrayList(u32) = .empty,
    last_seen: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    tail: u32 = 0,
    /// Events were appended in position order (no sort needed).
    ordered: bool = true,

    pub fn deinit(p: *Parser) void {
        inline for (.{ "marks", "events", "delims", "brackets", "ticks", "tick_next", "dollars", "dollar_next", "label_buf" }) |f| {
            @field(p, f).deinit(p.gpa);
        }
        p.last_seen.deinit(p.gpa);
    }

    pub fn configure(p: *Parser, src: []const u8, opts: node.Options) void {
        p.src = src;
        p.opts = opts;
        @memset(&p.special, false);
        for ("\\`*_[]!<&") |c| p.special[c] = true;
        if (opts.strikethrough) p.special['~'] = true;
        if (opts.math) p.special['$'] = true;
        if (opts.autolinks) {
            p.special[':'] = true;
            p.special['.'] = true;
            p.special['@'] = true;
        }
    }

    /// Parse `segs` as inline content into children of the builder's top node.
    pub fn parse(p: *Parser, b: *Builder, segs: []const Seg) !void {
        if (segs.len == 0) return;
        p.marks.clearRetainingCapacity();
        p.events.clearRetainingCapacity();
        p.ordered = true;
        try p.scanMarks(segs);
        try p.resolve(segs);
        if (!p.ordered) std.sort.pdq(Event, p.events.items, {}, Event.lessThan);
        try p.emit(b, segs);
    }

    // ================================================================ scan

    fn event(p: *Parser, e: Event) !void {
        const items = p.events.items;
        if (items.len > 0 and items[items.len - 1].pos > e.pos) p.ordered = false;
        try p.events.append(p.gpa, e);
    }

    fn atom(p: *Parser, m: Mark) !void {
        var a = m;
        a.tag = .atom;
        try p.marks.append(p.gpa, a);
    }

    fn scanMarks(p: *Parser, segs: []const Seg) !void {
        const src = p.src;
        try p.collectRuns(segs);
        const limit = segs[segs.len - 1].end;
        var close_paren: NextFinder = .{ .needle = "\\)" };
        var close_brack: NextFinder = .{ .needle = "\\]" };
        var html_finders: rawhtml.Finders = .{};

        var si: usize = 0;
        var i: usize = segs[0].start;
        var floor: usize = i; // bytes in [floor, i) are plain text
        var tk: usize = 0; // backtick-run cursor
        var dk: usize = 0; // dollar-run cursor

        seg_loop: while (true) {
            const seg = segs[si];
            while (i < seg.end) {
                while (true) {
                    i = scan.skipPlain(src, i, seg.end);
                    if (i >= seg.end or p.special[src[i]]) break;
                    i += 1;
                }
                if (i >= seg.end) break;
                const c = src[i];
                var jump: ?usize = null; // set when an atom consumed [i, jump)
                switch (c) {
                    '\\' => {
                        if (i + 1 >= seg.end) {
                            if (si + 1 < segs.len) {
                                try p.atom(.{ .tag = .atom, .kind = .hard_break, .pos = @intCast(i), .end = segs[si + 1].start, .c0 = @intCast(i), .c1 = @intCast(i) });
                                si += 1;
                                i = segs[si].start;
                                floor = i;
                                continue :seg_loop;
                            }
                            i += 1;
                            continue;
                        }
                        const n = src[i + 1];
                        if (p.opts.math and (n == '(' or n == '[')) {
                            const f = if (n == '(') &close_paren else &close_brack;
                            if (f.find(src, i + 2, limit)) |close| {
                                const body = src[i + 2 .. close];
                                const ok = if (n == '(')
                                    std.mem.indexOfNone(u8, body, " \t\r\n") != null
                                else
                                    std.mem.indexOfAny(u8, body, "\\^_=") != null;
                                if (ok) {
                                    try p.atom(.{ .tag = .atom, .kind = .math_span, .flags = node.math_latex | (if (n == '[') node.math_display else 0), .pos = @intCast(i), .end = @intCast(close + 2), .c0 = @intCast(i + 2), .c1 = @intCast(close) });
                                    jump = close + 2;
                                }
                            }
                        }
                        if (jump == null) {
                            if (scan.isPunct(n)) {
                                try p.atom(.{ .tag = .atom, .kind = .text, .pos = @intCast(i), .end = @intCast(i + 2), .c0 = @intCast(i + 1), .c1 = @intCast(i + 2) });
                                jump = i + 2;
                            } else {
                                i += 1;
                                continue;
                            }
                        }
                    },
                    '`' => {
                        while (p.ticks.items[tk].pos + p.ticks.items[tk].len <= i) tk += 1;
                        const r = p.ticks.items[tk];
                        const run_end = r.pos + r.len;
                        const L: u32 = @intCast(run_end - i);
                        const nxt = if (i == r.pos) p.tick_next.items[tk][0] else p.tick_next.items[tk][1];
                        if (nxt == none or i > r.pos + 1) {
                            i = run_end;
                            continue;
                        }
                        const closer = p.ticks.items[nxt];
                        const span = codeSpanContent(src, segs, si, @intCast(i + L), closer.pos);
                        try p.atom(.{ .tag = .atom, .kind = .code_span, .pos = @intCast(i), .end = closer.pos + closer.len, .c0 = span.start, .c1 = span.end });
                        jump = closer.pos + closer.len;
                    },
                    '*', '_', '~' => {
                        const run = scan.runLen(src, i, seg.end, c);
                        if (c == '~' and run > 2) {
                            i += run;
                            continue;
                        }
                        const cb = scan.classBefore(src, seg.start, i);
                        const ca = scan.classAfter(src, i + run, seg.end);
                        const ws_b = cb == .space;
                        const ws_a = ca == .space;
                        const p_b = cb == .punct;
                        const p_a = ca == .punct;
                        const left = !ws_a and (!p_a or ws_b or p_b);
                        const right = !ws_b and (!p_b or ws_a or p_a);
                        var can_open = left;
                        var can_close = right;
                        if (c == '_') {
                            can_open = left and (!right or p_b);
                            can_close = right and (!left or p_a);
                        }
                        if (can_open or can_close) {
                            try p.marks.append(p.gpa, .{ .tag = .delim, .ch = c, .can_open = can_open, .can_close = can_close, .pos = @intCast(i), .end = @intCast(i + run) });
                        }
                        i += run;
                        continue;
                    },
                    '[' => {
                        if (p.opts.wikilinks and i + 1 < seg.end and src[i + 1] == '[') {
                            if (wikilink(src, i, seg.end)) |m| {
                                try p.atom(m);
                                jump = m.end;
                            }
                        } else if (p.opts.footnotes and i + 1 < seg.end and src[i + 1] == '^') {
                            if (footnoteRef(src, i, seg.end)) |m| {
                                try p.atom(m);
                                jump = m.end;
                            }
                        } else if (p.opts.xrefs and i + 1 < seg.end and src[i + 1] == '@') {
                            if (xref(src, i, seg.end)) |m| {
                                try p.atom(m);
                                jump = m.end;
                            }
                        }
                        if (jump == null) {
                            try p.marks.append(p.gpa, .{ .tag = .open, .pos = @intCast(i), .end = @intCast(i + 1), .si = @intCast(si) });
                            i += 1;
                            floor = i;
                            continue;
                        }
                    },
                    '!' => {
                        // `![[target]]` (an embed, with wikilinks on): the `!` stays literal text and
                        // the wikilink parses as usual; consumers see the `!` before its outer range.
                        if (p.opts.wikilinks and i + 2 < seg.end and src[i + 1] == '[' and src[i + 2] == '[' and wikilink(src, i + 1, seg.end) != null) {
                            i += 1;
                        } else if (i + 1 < seg.end and src[i + 1] == '[') {
                            try p.marks.append(p.gpa, .{ .tag = .image, .pos = @intCast(i), .end = @intCast(i + 2), .si = @intCast(si) });
                            i += 2;
                            floor = i;
                        } else i += 1;
                        continue;
                    },
                    ']' => {
                        try p.marks.append(p.gpa, .{ .tag = .close, .pos = @intCast(i), .end = @intCast(i + 1), .si = @intCast(si) });
                        i += 1;
                        floor = i;
                        continue;
                    },
                    '<' => {
                        if (autolink(src, i, seg.end)) |m| {
                            try p.atom(m);
                            jump = m.end;
                        } else if (rawhtml.inlineHtml(src, segs, si, i, limit, &html_finders)) |e| {
                            try p.atom(.{ .tag = .atom, .kind = .html_inline, .pos = @intCast(i), .end = @intCast(e), .c0 = @intCast(i), .c1 = @intCast(e) });
                            jump = e;
                        } else {
                            i += 1;
                            continue;
                        }
                    },
                    '&' => {
                        if (entity(src, i, seg.end)) |e| {
                            try p.atom(.{ .tag = .atom, .kind = .entity, .pos = @intCast(i), .end = @intCast(e), .c0 = @intCast(i), .c1 = @intCast(e) });
                            jump = e;
                        } else {
                            i += 1;
                            continue;
                        }
                    },
                    '$' => {
                        while (dk < p.dollars.items.len and p.dollars.items[dk].pos + p.dollars.items[dk].len <= i) dk += 1;
                        if (dk >= p.dollars.items.len or p.dollars.items[dk].pos != i) {
                            i += 1; // escaped
                            continue;
                        }
                        const r = p.dollars.items[dk];
                        const nxt = p.dollar_next.items[dk];
                        const opener_ok = r.len <= 2 and nxt != none and !(i > seg.start and scan.isAlnum(src[i - 1])) and
                            (if (r.len == 1) i + 1 < seg.end and !scan.isWs(src[i + 1]) else p.dollars.items[nxt].pos > i + 2);
                        if (!opener_ok) {
                            i += r.len;
                            continue;
                        }
                        const closer = p.dollars.items[nxt];
                        try p.atom(.{ .tag = .atom, .kind = .math_span, .flags = if (r.len == 2) node.math_display else 0, .pos = @intCast(i), .end = closer.pos + closer.len, .c0 = @intCast(i + r.len), .c1 = closer.pos });
                        jump = closer.pos + closer.len;
                    },
                    ':', '.', '@' => {
                        if (if (c == '@') bareEmail(src, i, @max(floor, seg.start), seg.end) else bareUrl(src, i, @max(floor, seg.start), seg.end)) |m| {
                            try p.atom(m);
                            jump = m.end;
                        } else {
                            i += 1;
                            continue;
                        }
                    },
                    else => {
                        i += 1;
                        continue;
                    },
                }
                // An atom consumed [i, jump), possibly across lines.
                i = jump.?;
                floor = i;
                if (i > seg.end) {
                    while (i > segs[si].end) si += 1;
                    continue :seg_loop;
                }
            }
            if (si + 1 >= segs.len) break;
            const te = scan.trimEnd(src, @max(floor, seg.start), seg.end);
            const hard = seg.end - te >= 2;
            try p.atom(.{ .tag = .atom, .kind = if (hard) .hard_break else .soft_break, .pos = @intCast(te), .end = segs[si + 1].start, .c0 = @intCast(te), .c1 = @intCast(te) });
            si += 1;
            i = segs[si].start;
            floor = i;
        }
    }

    /// Pre-pass: backtick runs (with next-same-length links) and `$` runs
    /// (with next-valid-closer links). One forward pass to collect, one
    /// backward pass to link — O(n) total.
    fn collectRuns(p: *Parser, segs: []const Seg) !void {
        const src = p.src;
        p.ticks.clearRetainingCapacity();
        p.dollars.clearRetainingCapacity();
        const want_dollar = p.opts.math;
        for (segs) |seg| {
            const line = src[0..seg.end];
            var i: usize = seg.start;
            while (std.mem.indexOfScalarPos(u8, line, i, '`')) |at| {
                const n = scan.runLen(src, at, seg.end, '`');
                try p.ticks.append(p.gpa, .{ .pos = @intCast(at), .len = @intCast(n) });
                i = at + n;
            }
            if (!want_dollar) continue;
            i = seg.start;
            while (std.mem.indexOfScalarPos(u8, line, i, '$')) |at| {
                const n = scan.runLen(src, at, seg.end, '$');
                i = at + n;
                // An escaped `$` is literal (and can't close math); the rest
                // of its run still counts.
                var bs: usize = 0;
                while (at - bs > seg.start and src[at - bs - 1] == '\\') bs += 1;
                const s0 = if (bs % 2 == 1) at + 1 else at;
                if (s0 == i) continue;
                const len = i - s0;
                // A single `$` closes only after a non-space and before a non-digit.
                const can_close = !(i < seg.end and scan.isAlnum(src[i])) and
                    (len == 2 or (s0 > seg.start and !scan.isWs(src[s0 - 1])));
                try p.dollars.append(p.gpa, .{ .pos = @intCast(s0), .len = @intCast(len), .can_close = can_close });
            }
        }
        // Backticks: [0] = next run of the same length, [1] = next run one
        // shorter (for an opener whose first backtick was escaped).
        try p.tick_next.resize(p.gpa, p.ticks.items.len);
        p.last_seen.clearRetainingCapacity();
        var k = p.ticks.items.len;
        while (k > 0) {
            k -= 1;
            const len = p.ticks.items[k].len;
            p.tick_next.items[k] = .{ p.last_seen.get(len) orelse none, if (len > 1) p.last_seen.get(len - 1) orelse none else none };
            try p.last_seen.put(p.gpa, len, @intCast(k));
        }
        // Dollars: next run of the same length (1 or 2) that may close.
        try p.dollar_next.resize(p.gpa, p.dollars.items.len);
        var last: [3]u32 = .{ none, none, none };
        k = p.dollars.items.len;
        while (k > 0) {
            k -= 1;
            const r = p.dollars.items[k];
            p.dollar_next.items[k] = if (r.len <= 2) last[r.len] else none;
            if (r.len <= 2 and r.can_close) last[r.len] = @intCast(k);
        }
    }

    // ============================================================= resolve

    fn resolve(p: *Parser, segs: []const Seg) !void {
        p.delims.clearRetainingCapacity();
        p.brackets.clearRetainingCapacity();
        try p.delims.append(p.gpa, .{ .ch = 0, .can_open = false, .can_close = false, .start = 0, .end = 0, .orig = 0, .prev = none, .next = none });
        p.tail = 0;
        var inactive_floor: usize = 0;

        var mi: usize = 0;
        while (mi < p.marks.items.len) : (mi += 1) {
            const m = p.marks.items[mi];
            switch (m.tag) {
                .atom => try p.event(.{ .tag = .atom, .pos = m.pos, .end = m.end, .kind = m.kind, .flags = m.flags, .c0 = m.c0, .c1 = m.c1, .a0 = m.a0, .a1 = m.a1 }),
                .delim => {
                    const idx: u32 = @intCast(p.delims.items.len);
                    try p.delims.append(p.gpa, .{ .ch = m.ch, .can_open = m.can_open, .can_close = m.can_close, .start = m.pos, .end = m.end, .orig = m.end - m.pos, .prev = p.tail, .next = none });
                    p.delims.items[p.tail].next = idx;
                    p.tail = idx;
                },
                .open, .image => try p.brackets.append(p.gpa, .{ .pos = m.pos, .si = m.si, .image = m.tag == .image, .bottom = p.tail }),
                .close => {
                    if (p.brackets.items.len == 0) continue;
                    const b = p.brackets.pop().?;
                    const depth = p.brackets.items.len;
                    const inactive = !b.image and depth < inactive_floor;
                    inactive_floor = @min(inactive_floor, depth);
                    if (inactive) continue;
                    if (!b.image and p.opts.attributes) {
                        if (spanAttrs(p.src, m.pos + 1, segs[m.si].end)) |ae| {
                            // `[text]{attrs}`: a span; may hold links, so the
                            // brackets below it stay active.
                            try p.processEmphasis(b.bottom);
                            try p.event(.{ .tag = .open, .pos = b.pos, .kind = .span, .c0 = b.pos + 1, .a0 = m.pos + 1, .a1 = @intCast(ae) });
                            try p.event(.{ .tag = .close, .pos = m.pos, .end = @intCast(ae) });
                            while (mi + 1 < p.marks.items.len and p.marks.items[mi + 1].pos < ae) mi += 1;
                            continue;
                        }
                    }
                    var tgt = try p.linkTarget(segs, m, b) orelse continue;
                    // `![alt](src){attrs}`: the attributes belong to the image
                    // (its outer range runs through `}`; see `Doc.imageAttrs`).
                    if (b.image and p.opts.attributes) {
                        if (spanAttrs(p.src, tgt.end, segs[m.si].end)) |ae| tgt.end = @intCast(ae);
                    }
                    try p.processEmphasis(b.bottom);
                    const kind: Kind = if (b.image) .image else .link;
                    try p.event(.{ .tag = .open, .pos = b.pos, .kind = kind, .c0 = b.pos + @as(u32, if (b.image) 2 else 1), .a0 = tgt.dest.start, .a1 = tgt.dest.end });
                    try p.event(.{ .tag = .close, .pos = m.pos, .end = tgt.end });
                    if (!b.image) inactive_floor = p.brackets.items.len;
                    while (mi + 1 < p.marks.items.len and p.marks.items[mi + 1].pos < tgt.end) mi += 1;
                },
            }
        }
        try p.processEmphasis(0);
    }

    const Target = struct { dest: Range, end: u32 };

    fn linkTarget(p: *Parser, segs: []const Seg, m: Mark, b: Bracket) !?Target {
        const src = p.src;
        const seg_end = segs[m.si].end;
        const after = m.pos + 1;
        if (after < seg_end and src[after] == '(') {
            if (link.parseInlineTail(src, segs, m.si, after)) |t| return .{ .dest = t.dest, .end = t.end };
        }
        if (p.refs.count() == 0) return null;
        var label: Range = .{ .start = b.pos + @as(u32, if (b.image) 2 else 1), .end = m.pos };
        var label_si: usize = b.si;
        var end: u32 = after;
        if (after < seg_end and src[after] == '[') {
            if (after + 1 < seg_end and src[after + 1] == ']') {
                end = after + 2; // collapsed: [label][]
            } else {
                var c = link.Cursor.at(src, segs, m.si, after);
                label = link.parseLabel(&c) orelse return null;
                label_si = m.si;
                end = @intCast(c.pos);
            }
        }
        if (label.end - label.start > link.max_label) return null;
        try link.normalizeLabel(&p.label_buf, p.gpa, src, segs, label_si, label);
        const ref = p.refs.get(p.label_buf.items) orelse return null;
        return .{ .dest = ref.dest, .end = end };
    }

    fn unlink(p: *Parser, x: u32) void {
        const d = p.delims.items[x];
        p.delims.items[d.prev].next = d.next;
        if (d.next != none) p.delims.items[d.next].prev = d.prev else p.tail = d.prev;
    }

    /// CommonMark "process emphasis" over delimiters above `bottom`.
    fn processEmphasis(p: *Parser, bottom: u32) !void {
        // openers_bottom[char][closer can_open][orig % 3]
        var ob: [3][2][3]u32 = undefined;
        for (&ob) |*a| for (a) |*b| for (b) |*c| {
            c.* = bottom;
        };
        var c = p.delims.items[bottom].next;
        while (c != none) {
            const d = p.delims.items[c];
            if (!d.can_close) {
                c = d.next;
                continue;
            }
            const ci: usize = switch (d.ch) {
                '*' => 0,
                '_' => 1,
                else => 2,
            };
            const slot = &ob[ci][@intFromBool(d.can_open)][d.orig % 3];
            var o = d.prev;
            var found = false;
            while (o != none and o > slot.* and o > bottom) {
                const od = p.delims.items[o];
                if (od.ch == d.ch and od.can_open) {
                    if (d.ch == '~') {
                        found = od.end - od.start == d.end - d.start;
                    } else {
                        const odd = (d.can_open or od.can_close) and (od.orig + d.orig) % 3 == 0 and !(od.orig % 3 == 0 and d.orig % 3 == 0);
                        found = !odd;
                    }
                    if (found) break;
                }
                o = od.prev;
            }
            if (!found) {
                slot.* = d.prev;
                const next = d.next;
                if (!d.can_open) p.unlink(c);
                c = next;
                continue;
            }
            const od = &p.delims.items[o];
            const dd = &p.delims.items[c];
            const ocnt = od.end - od.start;
            const dcnt = dd.end - dd.start;
            const n: u32 = if (d.ch == '~') dcnt else if (ocnt >= 2 and dcnt >= 2) 2 else 1;
            const kind: Kind = if (d.ch == '~') .strikethrough else if (n == 2) .strong else .emph;
            od.end -= n;
            try p.event(.{ .tag = .open, .pos = od.end, .kind = kind, .c0 = od.end + n });
            try p.event(.{ .tag = .close, .pos = dd.start, .end = dd.start + n });
            dd.start += n;
            // Delimiters between opener and closer can no longer match.
            od.next = c;
            dd.prev = o;
            if (od.end == od.start) p.unlink(o);
            if (dd.start == dd.end) {
                const next = dd.next;
                p.unlink(c);
                c = next;
            }
        }
        p.delims.items[bottom].next = none;
        p.tail = bottom;
    }

    // ================================================================ emit

    fn emit(p: *Parser, b: *Builder, segs: []const Seg) !void {
        const src = p.src;
        const last = segs[segs.len - 1];
        const end = scan.trimEnd(src, last.start, last.end);
        var cursor: usize = segs[0].start;
        for (p.events.items) |ev| {
            if (ev.pos > cursor) try b.text(cursor, ev.pos, 0);
            switch (ev.tag) {
                .open => {
                    const idx = try b.add(.{ .kind = ev.kind, .flags = ev.flags, .off = ev.c0, .len = 0, .outer_off = ev.pos, .outer_len = 0, .aux_off = ev.a0, .aux_len = ev.a1 - ev.a0 });
                    try b.push(idx, none);
                    cursor = ev.c0;
                },
                .close => {
                    const idx = b.pop();
                    const n = &b.nodes.items[idx];
                    n.len = ev.pos - n.off;
                    n.outer_len = ev.end - n.outer_off;
                    cursor = ev.end;
                },
                .atom => {
                    const idx = try b.add(.{ .kind = ev.kind, .flags = ev.flags, .off = ev.c0, .len = ev.c1 - ev.c0, .outer_off = ev.pos, .outer_len = ev.end - ev.pos, .aux_off = ev.a0, .aux_len = ev.a1 - ev.a0 });
                    if (ev.kind == .code_span or ev.kind == .math_span or ev.kind == .html_inline) {
                        try b.push(idx, none);
                        try pieces(b, segs, ev.c0, ev.c1);
                        _ = b.pop();
                    }
                    cursor = ev.end;
                },
            }
        }
        if (end > cursor) try b.text(cursor, end, 0);
    }
};

/// Emit the parts of `[s, e)` that fall on each line, as `text` nodes.
/// Renderers join consecutive pieces with a space (a folded line ending).
fn pieces(b: *Builder, segs: []const Seg, s: u32, e: u32) !void {
    for (segs) |seg| {
        if (seg.end < s) continue;
        if (seg.start > e) break;
        const ps = @max(s, seg.start);
        const pe = @min(e, seg.end);
        if (pe >= ps) try b.text(ps, pe, 0);
    }
}

/// Code span content per CommonMark: line endings fold to spaces, and one
/// leading + trailing space is stripped when both exist and the content isn't
/// all spaces. Works on segment boundaries so wrapped spans stay exact.
fn codeSpanContent(src: []const u8, segs: []const Seg, si_open: usize, s: u32, e: u32) Range {
    var si_end = si_open;
    while (e > segs[si_end].end) si_end += 1;
    var all_space = true;
    {
        var si = si_open;
        var i: usize = s;
        while (i < e) {
            if (i >= segs[si].end) {
                si += 1;
                i = segs[si].start;
                continue;
            }
            if (src[i] != ' ') {
                all_space = false;
                break;
            }
            i += 1;
        }
    }
    if (all_space) return .{ .start = s, .end = e };
    const first_sp = s >= segs[si_open].end or src[s] == ' ';
    const last_sp = e <= segs[si_end].start or src[e - 1] == ' ';
    if (!(first_sp and last_sp)) return .{ .start = s, .end = e };
    const ns: u32 = if (s < segs[si_open].end) s + 1 else segs[si_open + 1].start;
    const ne: u32 = if (e > segs[si_end].start) e - 1 else segs[si_end - 1].end;
    return .{ .start = ns, .end = @max(ns, ne) };
}

fn autolink(src: []const u8, i: usize, end: usize) ?Mark {
    var k = i + 1;
    // URI: scheme ':' then no spaces, '<' or '>'.
    if (k < end and scan.isAlpha(src[k])) {
        var j = k + 1;
        while (j < end and (scan.isAlnum(src[j]) or src[j] == '+' or src[j] == '.' or src[j] == '-')) : (j += 1) {}
        const slen = j - k;
        if (slen >= 2 and slen <= 32 and j < end and src[j] == ':') {
            j += 1;
            while (j < end and src[j] > ' ' and src[j] != '<' and src[j] != '>') : (j += 1) {}
            if (j < end and src[j] == '>') {
                return .{ .tag = .atom, .kind = .autolink, .pos = @intCast(i), .end = @intCast(j + 1), .c0 = @intCast(k), .c1 = @intCast(j), .a0 = @intCast(k), .a1 = @intCast(j) };
            }
        }
    }
    // Email.
    k = i + 1;
    while (k < end and (scan.isAlnum(src[k]) or std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", src[k]) != null)) : (k += 1) {}
    if (k == i + 1 or k >= end or src[k] != '@') return null;
    k += 1;
    var labels: usize = 0;
    while (true) {
        const ls = k;
        while (k < end and (scan.isAlnum(src[k]) or src[k] == '-') and k - ls < 63) : (k += 1) {}
        if (k == ls or src[ls] == '-' or src[k - 1] == '-') return null;
        labels += 1;
        if (k < end and src[k] == '.') {
            k += 1;
            continue;
        }
        break;
    }
    if (k >= end or src[k] != '>') return null;
    return .{ .tag = .atom, .kind = .autolink, .flags = node.autolink_email, .pos = @intCast(i), .end = @intCast(k + 1), .c0 = @intCast(i + 1), .c1 = @intCast(k), .a0 = @intCast(i + 1), .a1 = @intCast(k) };
}

/// `&name;`, `&#123;`, `&#x1F;`. Returns the offset past `;`.
fn entity(src: []const u8, i: usize, end: usize) ?usize {
    var k = i + 1;
    if (k < end and src[k] == '#') {
        k += 1;
        const hex = k < end and (src[k] == 'x' or src[k] == 'X');
        if (hex) k += 1;
        const ds = k;
        while (k < end and (if (hex) std.ascii.isHex(src[k]) else scan.isDigit(src[k]))) : (k += 1) {}
        const n = k - ds;
        if (n == 0 or n > (if (hex) @as(usize, 6) else 7) or k >= end or src[k] != ';') return null;
        return k + 1;
    }
    const ns = k;
    while (k < end and scan.isAlnum(src[k]) and k - ns <= 32) : (k += 1) {}
    if (k == ns or k >= end or src[k] != ';') return null;
    if (entities.lookup(src[ns..k]) == null) return null;
    return k + 1;
}

fn wikilink(src: []const u8, i: usize, end: usize) ?Mark {
    var k = i + 2;
    var pipe: ?usize = null;
    while (k + 1 < end) : (k += 1) {
        switch (src[k]) {
            '[' => return null,
            ']' => {
                if (src[k + 1] != ']') return null;
                const te = pipe orelse k;
                if (te == i + 2 or te - (i + 2) > 100) return null;
                var ls = if (pipe) |pp| pp + 1 else i + 2;
                var le = k;
                if (ls == k) {
                    ls = i + 2;
                    le = te;
                }
                return .{ .tag = .atom, .kind = .wikilink, .pos = @intCast(i), .end = @intCast(k + 2), .c0 = @intCast(ls), .c1 = @intCast(le), .a0 = @intCast(i + 2), .a1 = @intCast(te) };
            },
            '|' => if (pipe == null) {
                pipe = k;
            },
            else => {},
        }
    }
    return null;
}

/// `[@id]`: id characters are alphanumerics and `-_:.`. Citations extend it:
/// `[@a; @b]` cites several keys, `[@a, p. 12]` adds a locator. aux holds
/// everything between `[@` and `]`; zmd.doc splits it.
fn xref(src: []const u8, i: usize, end: usize) ?Mark {
    var k = i + 2;
    while (k < end and (scan.isAlnum(src[k]) or src[k] == '-' or src[k] == '_' or src[k] == ':' or src[k] == '.')) : (k += 1) {}
    if (k == i + 2 or k >= end) return null;
    if (src[k] == ';' or src[k] == ',') {
        var close = k;
        while (close < end and src[close] != ']') : (close += 1) {
            if (src[close] == '[' or src[close] == '\n' or close - i > 512) return null;
        }
        if (close >= end) return null;
        k = close;
    }
    if (src[k] != ']') return null;
    return .{ .tag = .atom, .kind = .xref, .pos = @intCast(i), .end = @intCast(k + 1), .c0 = @intCast(i + 2), .c1 = @intCast(k), .a0 = @intCast(i + 2), .a1 = @intCast(k) };
}

/// A valid `{attrs}` starting exactly at `pos`; returns the offset past `}`.
fn spanAttrs(src: []const u8, pos: usize, end: usize) ?usize {
    if (pos >= end or src[pos] != '{') return null;
    const limit = @min(end, pos + attrs.max_len);
    const close = std.mem.indexOfScalarPos(u8, src[0..limit], pos, '}') orelse return null;
    if (!attrs.isValid(src[pos .. close + 1])) return null;
    return close + 1;
}

fn footnoteRef(src: []const u8, i: usize, end: usize) ?Mark {
    var k = i + 2;
    while (k < end and k - i < link.max_label) : (k += 1) {
        const c = src[k];
        if (c == ']') {
            if (k == i + 2) return null;
            return .{ .tag = .atom, .kind = .footnote_ref, .pos = @intCast(i), .end = @intCast(k + 1), .c0 = @intCast(i + 2), .c1 = @intCast(k), .a0 = @intCast(i + 2), .a1 = @intCast(k) };
        }
        if (scan.isWs(c) or c == '[') return null;
    }
    return null;
}

/// GFM extended email autolink: `local@domain.tld`, found from its `@`.
fn bareEmail(src: []const u8, i: usize, floor: usize, end: usize) ?Mark {
    var s = i;
    while (s > floor and (scan.isAlnum(src[s - 1]) or std.mem.indexOfScalar(u8, ".+-_", src[s - 1]) != null)) s -= 1;
    if (s == i) return null;
    var k = i + 1;
    var dots: usize = 0;
    while (k < end) : (k += 1) {
        const c = src[k];
        if (c == '.') {
            if (k + 1 >= end or !scan.isAlnum(src[k + 1])) break;
            dots += 1;
        } else if (!(scan.isAlnum(c) or c == '-' or c == '_')) break;
    }
    if (dots == 0 or k == i + 1 or src[k - 1] == '-' or src[k - 1] == '_') return null;
    return .{ .tag = .atom, .kind = .autolink, .flags = node.autolink_email, .pos = @intCast(s), .end = @intCast(k), .c0 = @intCast(s), .c1 = @intCast(k), .a0 = @intCast(s), .a1 = @intCast(k) };
}

/// GFM extended autolinks: `http(s)://…`, `ftp://…` (triggered on `:`) and
/// `www.…` (triggered on `.`). `floor` bounds how far back the scheme may
/// start, so the link never overlaps an earlier mark.
fn bareUrl(src: []const u8, i: usize, floor: usize, end: usize) ?Mark {
    var s: usize = undefined;
    var host: usize = undefined;
    var flags: u16 = 0;
    if (src[i] == ':') {
        if (i + 2 >= end or src[i + 1] != '/' or src[i + 2] != '/') return null;
        const schemes = [_][]const u8{ "https", "http", "ftp" };
        var ok = false;
        for (schemes) |sc| {
            if (i >= floor + sc.len and std.ascii.eqlIgnoreCase(src[i - sc.len .. i], sc)) {
                s = i - sc.len;
                ok = true;
                break;
            }
        }
        if (!ok) return null;
        host = i + 3;
    } else {
        if (i < floor + 3 or !std.mem.eql(u8, src[i - 3 .. i], "www")) return null;
        s = i - 3;
        host = s;
        flags = node.autolink_www;
    }
    if (s > floor and !(scan.isWs(src[s - 1]) or std.mem.indexOfScalar(u8, "*_~(", src[s - 1]) != null)) return null;
    // Domain: [alnum_-]+ separated by '.', at least one '.', no '_' in the
    // last two labels.
    var k = host;
    var dots: usize = 0;
    var us_last: usize = 0; // underscores in the current label
    var us_prev: usize = 0;
    while (k < end) : (k += 1) {
        const c = src[k];
        if (c == '.') {
            if (k + 1 >= end or !(scan.isAlnum(src[k + 1]) or src[k + 1] == '-' or src[k + 1] == '_')) break;
            dots += 1;
            us_prev = us_last;
            us_last = 0;
        } else if (c == '_') {
            us_last += 1;
        } else if (!(scan.isAlnum(c) or c == '-' or c >= 0x80)) break;
    }
    if (k == host or dots == 0 or us_last > 0 or us_prev > 0) return null;
    // Path: up to whitespace or '<'.
    while (k < end and !scan.isWs(src[k]) and src[k] != '<') : (k += 1) {}
    // Trailing punctuation isn't part of the link.
    var e = k;
    var open: usize = 0;
    var close: usize = 0;
    for (src[s..e]) |x| {
        if (x == '(') open += 1 else if (x == ')') close += 1;
    }
    while (e > host) {
        const c = src[e - 1];
        if (std.mem.indexOfScalar(u8, "?!.,:*_~'\"", c) != null) {
            e -= 1;
        } else if (c == ')') {
            if (close > open) {
                close -= 1;
                e -= 1;
            } else break;
        } else if (c == ';') {
            var j = e - 1;
            while (j > host and scan.isAlnum(src[j - 1])) j -= 1;
            if (j > host and src[j - 1] == '&') e = j - 1 else break;
        } else break;
    }
    if (e <= host) return null;
    return .{ .tag = .atom, .kind = .autolink, .flags = flags, .pos = @intCast(s), .end = @intCast(e), .c0 = @intCast(s), .c1 = @intCast(e), .a0 = @intCast(s), .a1 = @intCast(e) };
}
