//! Block structure: phase 1 of the parse.
//!
//! A line-oriented pass in the style of cmark. For each line:
//!   1. walk the open containers (quote, list item, footnote) and consume
//!      their continuation markers;
//!   2. let a code-like leaf (fenced/indented code, display math) take the
//!      line verbatim;
//!   3. open new blocks greedily (containers, then at most one leaf);
//!   4. hand what's left to the paragraph or table being built.
//!
//! Output is a scratch tree (`blocks`, in pre-order) whose leaves reference
//! line segments (`segs`). Leaves are materialized only when they close, which
//! is what keeps the array pre-order: a closed block never gains children.
//!
//! Linear by construction: the line cursor tracks columns incrementally (each
//! container consumes from where the previous one stopped — nothing is
//! re-measured), container nesting is capped, and no step scans past the
//! current line except reference-definition parsing, which is bounded.

const std = @import("std");
const scan = @import("scan.zig");
const link = @import("link.zig");
const node = @import("../node.zig");
const rawhtml = @import("rawhtml.zig");
const attrs = @import("attrs.zig");

const Kind = node.Kind;
const Seg = link.Seg;
const Range = link.Range;
const Options = node.Options;
const Allocator = std.mem.Allocator;

/// Containers deeper than this are not opened; the rest of the line is text.
/// Protects the parser and, more importantly, every recursive consumer.
pub const max_depth = 96;

pub const Body = enum(u8) {
    none,
    /// segs are inline content (paragraph, heading).
    inlines,
    /// segs are raw lines, one `text` child each (code, math, frontmatter).
    lines,
    /// segs are table rows; `extra` indexes the column alignments.
    table,
};

pub const Block = struct {
    kind: Kind,
    flags: u16 = 0,
    body: Body = .none,
    parent: u32,
    outer_start: u32,
    outer_end: u32,
    off: u32 = 0,
    len: u32 = 0,
    aux_off: u32 = 0,
    aux_len: u32 = 0,
    seg_start: u32 = 0,
    seg_end: u32 = 0,
    extra: u32 = 0,
};

pub const Frame = struct {
    block: u32,
    kind: Kind,
    /// list_item: columns of indentation that continue the item.
    indent: u32 = 0,
    marker: u8 = 0,
    ordered: bool = false,
    has_content: bool = false,
    /// A blank line was seen inside this container (list looseness).
    saw_blank: bool = false,
    start_line: u32 = 0,
};

const LeafKind = enum { none, paragraph, fenced, indented, math, table, html };

const Leaf = struct {
    kind: LeafKind = .none,
    parent: u32 = 0,
    seg_start: u32 = 0,
    outer_start: u32 = 0,
    fence_char: u8 = 0,
    fence_len: u32 = 0,
    fence_indent: u32 = 0,
    info: Range = .{},
    /// paragraph leaf that is a `: caption`.
    caption: bool = false,
    ncols: u32 = 0,
    align_start: u32 = 0,
    html_cond: u8 = 0,
};

/// The current line, with a column-aware cursor. `partial` > 0 means `pos` is
/// on a tab of which only some columns have been consumed.
const Line = struct {
    src: []const u8,
    start: usize,
    end: usize,
    pos: usize,
    col: usize = 0,
    partial: usize = 0,
    /// Cached `indent()`. Consuming whitespace only shrinks `cols`, so one
    /// scan of the leading whitespace serves every container on the line.
    cache: ?Indent = null,

    const Indent = struct { cols: usize, pos: usize };

    fn indent(l: *Line) Indent {
        if (l.cache) |c| return c;
        const c = l.measure();
        l.cache = c;
        return c;
    }

    /// Columns of whitespace from the cursor to the first non-space byte.
    fn measure(l: *const Line) Indent {
        var cols: usize = l.partial;
        var col = l.col + l.partial;
        var i = if (l.partial > 0) l.pos + 1 else l.pos;
        while (i < l.end) : (i += 1) {
            switch (l.src[i]) {
                ' ' => {
                    cols += 1;
                    col += 1;
                },
                '\t' => {
                    const w = 4 - col % 4;
                    cols += w;
                    col += w;
                },
                else => break,
            }
        }
        return .{ .cols = cols, .pos = i };
    }

    /// Consume up to `n` columns of whitespace, splitting a tab if needed.
    fn advanceCols(l: *Line, n_in: usize) void {
        var n = n_in;
        defer if (l.cache) |*c| {
            c.cols -= @min(c.cols, n_in - n);
        };
        while (n > 0 and l.pos < l.end) {
            if (l.partial > 0) {
                const take = @min(l.partial, n);
                l.partial -= take;
                l.col += take;
                n -= take;
                if (l.partial == 0) l.pos += 1;
                continue;
            }
            switch (l.src[l.pos]) {
                ' ' => {
                    l.pos += 1;
                    l.col += 1;
                    n -= 1;
                },
                '\t' => {
                    const w = 4 - l.col % 4;
                    if (w <= n) {
                        l.pos += 1;
                        l.col += w;
                        n -= w;
                    } else {
                        l.partial = w - n;
                        l.col += n;
                        n = 0;
                    }
                },
                else => return,
            }
        }
    }

    /// Consume one byte that is not whitespace.
    fn bump(l: *Line, n: usize) void {
        l.cache = null;
        l.partial = 0;
        l.pos += n;
        l.col += n;
    }

    /// Skip the optional single space after `>` (or one column of a tab).
    fn optionalSpace(l: *Line) void {
        if (l.pos < l.end and (l.src[l.pos] == ' ' or l.src[l.pos] == '\t')) l.advanceCols(1);
    }

    /// Content start: skip all remaining whitespace.
    fn contentStart(l: *Line) usize {
        return l.indent().pos;
    }
};

pub const Parser = struct {
    gpa: Allocator,
    src: []const u8 = "",
    opts: Options = .{},
    blocks: std.ArrayList(Block) = .empty,
    segs: std.ArrayList(Seg) = .empty,
    aligns: std.ArrayList(node.Align) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    refs: *link.RefMap,
    leaf: Leaf = .{},
    ln: Line = undefined,
    line_no: u32 = 0,
    matched: usize = 1,
    /// End of the last non-blank line consumed; closing blocks end here.
    last_content_end: u32 = 0,
    /// Sync points of the last run (see `Sync`), in source order.
    syncs: std.ArrayList(Sync) = .empty,
    /// The run being resumed, if any, and how far its candidates are read.
    res: ?Resume = null,
    cand: usize = 0,
    /// Where a resumed run rejoined the old parse: the sync point, its index
    /// in `res.old`, and `last_content_end` there.
    stop: ?struct { pos: u32, index: usize, lce: u32 } = null,

    pub fn deinit(p: *Parser) void {
        p.blocks.deinit(p.gpa);
        p.segs.deinit(p.gpa);
        p.aligns.deinit(p.gpa);
        p.frames.deinit(p.gpa);
        p.label_buf.deinit(p.gpa);
        p.syncs.deinit(p.gpa);
    }

    /// A point where the parse can be resumed: everything before it is
    /// final, and everything after it follows from the text after it and a
    /// small state, recorded here.
    ///   clean  a line start where only the document is open and nothing is
    ///          being built;
    ///   line   a line start inside a top-level block quote, `:::` div or
    ///          footnote, with nothing being built inside it;
    ///   item   the moment an item of a top-level list opens, the item
    ///          before it closed (resumed at its line's start).
    pub const Sync = struct {
        pos: u32,
        kind: Point,
        /// The open container (line, item): its block in the run that
        /// recorded it (a node index once a Document has it); none if clean.
        container: u32 = node.none,
        /// The first block created at or after this point (a node index
        /// once a Document has it).
        next: u32,
        /// The container's frame (`block` and `start_line` zeroed) and its
        /// block's flags at this point.
        frame: Frame = .{ .block = 0, .kind = .document },
        flags: u16 = 0,
        /// line: where the last content before this point ended (where the
        /// container ends if it closes with nothing more in it), at least
        /// the container's start (closing clamps to it, so earlier is the same).
        lce: u32 = 0,

        pub const Point = enum(u8) { clean, line, item };

        /// Whether two points have the same parser state (positions and
        /// identities aside): from either, the same text parses the same.
        pub fn sameState(a: Sync, b: Sync) bool {
            return a.kind == b.kind and a.flags == b.flags and a.frame.kind == b.frame.kind and
                a.frame.indent == b.frame.indent and a.frame.marker == b.frame.marker and
                a.frame.ordered == b.frame.ordered and a.frame.has_content == b.frame.has_content and
                a.frame.saw_blank == b.frame.saw_blank;
        }
    };

    /// Where an incremental re-parse starts and where it may stop.
    pub const Resume = struct {
        /// The sync point to start from (before the edit, so unmoved).
        from: Sync,
        /// For a line or item point: the open container, restored as block 1.
        container: ?Block = null,
        /// The old container's node; old points naming it can be rejoined.
        container_node: u32 = node.none,
        /// The previous parse's sync points at or after the edit's end; they
        /// sit at `pos + delta` in the new text.
        old: []const Sync,
        delta: i64,
    };

    pub fn run(p: *Parser, src: []const u8, opts: Options) !void {
        _ = try p.runFrom(src, opts, null);
    }

    /// Run from the start, or from `res.from` until the new parse rejoins
    /// the old one at a sync point in the same state (`stop` says which).
    /// Returns where it stopped, or `src.len`. The blocks are those between
    /// (after the document and a restored container).
    pub fn runFrom(p: *Parser, src: []const u8, opts: Options, res: ?Resume) !u32 {
        p.src = src;
        p.opts = opts;
        p.blocks.clearRetainingCapacity();
        p.segs.clearRetainingCapacity();
        p.aligns.clearRetainingCapacity();
        p.frames.clearRetainingCapacity();
        p.syncs.clearRetainingCapacity();
        p.leaf = .{};
        p.line_no = 0;
        p.last_content_end = 0;
        p.res = res;
        p.cand = 0;
        p.stop = null;

        try p.blocks.append(p.gpa, .{ .kind = .document, .parent = node.none, .outer_start = 0, .outer_end = @intCast(src.len), .len = @intCast(src.len) });
        try p.frames.append(p.gpa, .{ .block = 0, .kind = .document });

        var pos: usize = 0;
        if (res) |r| {
            pos = r.from.pos;
            p.line_no = 1;
            // At a clean point nothing open can reach back past it; inside a
            // container, its end is where its content last ended.
            p.last_content_end = if (r.from.kind == .line) r.from.lce else r.from.pos;
            if (r.container) |c| {
                _ = try p.addBlock(c);
                var f = r.from.frame;
                f.block = 1;
                try p.pushFrame(f);
            }
        } else if (opts.frontmatter) pos = try p.frontmatter();
        while (pos < src.len) {
            if (p.leaf.kind == .none) {
                const n = p.frames.items.len;
                const top = p.frames.items[n - 1];
                const s: ?Sync = if (n == 1)
                    .{ .pos = @intCast(pos), .kind = .clean, .next = @intCast(p.blocks.items.len) }
                else if (n == 2 and (top.kind == .block_quote or top.kind == .div or top.kind == .footnote_def))
                    .{ .pos = @intCast(pos), .kind = .line, .container = top.block, .next = @intCast(p.blocks.items.len), .frame = bare(top), .flags = p.blocks.items[top.block].flags, .lce = @max(p.last_content_end, p.blocks.items[top.block].outer_start) }
                else
                    null;
                if (s) |x| if (try p.sync(x)) return @intCast(pos);
            }
            const end = scan.lineEnd(src, pos);
            p.processLine(pos, end) catch |e| switch (e) {
                error.Rejoined => return p.stop.?.pos,
                else => |other| return other,
            };
            pos = scan.nextLine(src, end);
            p.line_no += 1;
        }
        try p.closeLeaf();
        while (p.frames.items.len > 1) p.closeTop();
        return @intCast(src.len);
    }

    fn bare(f: Frame) Frame {
        var b = f;
        b.block = 0;
        b.start_line = 0;
        return b;
    }

    /// Record a sync point, or, resuming, see whether the old parse had the
    /// same one here: then the run has rejoined it.
    fn sync(p: *Parser, s: Sync) !bool {
        if (p.res) |r| {
            const at: i64 = s.pos;
            while (p.cand < r.old.len and @as(i64, r.old[p.cand].pos) + r.delta < at) p.cand += 1;
            var j = p.cand;
            while (j < r.old.len and @as(i64, r.old[j].pos) + r.delta == at) : (j += 1) {
                const o = r.old[j];
                if (!o.sameState(s)) continue;
                // Inside a container: only the restored one, the same in both.
                if (s.kind != .clean and (r.container == null or s.container != 1 or o.container != r.container_node)) continue;
                p.stop = .{ .pos = s.pos, .index = j, .lce = p.last_content_end };
                return true;
            }
        }
        try p.syncs.append(p.gpa, s);
        return false;
    }

    // ---------------------------------------------------------------- lines

    fn processLine(p: *Parser, start: usize, end: usize) !void {
        p.ln = .{ .src = p.src, .start = start, .end = end, .pos = start };
        const src = p.src;

        // 1. Continue open containers.
        var matched: usize = 1;
        for (p.frames.items[1..], 1..) |*f, i| {
            const ok = switch (f.kind) {
                .block_quote => p.matchQuote(),
                .list_item => p.matchItem(f),
                .footnote_def => p.matchFootnote(),
                .def_desc => p.matchIndent(f),
                else => true, // lists, def lists and divs are transparent
            };
            if (!ok) break;
            matched = i + 1;
        }
        p.matched = matched;
        const all_matched = matched == p.frames.items.len;

        // 2. Code-like leaves take the line verbatim.
        switch (p.leaf.kind) {
            .fenced => if (all_matched) return p.fencedLine() else try p.closeLeaf(),
            .math => if (all_matched) return p.mathLine() else try p.closeLeaf(),
            .indented => if (all_matched and try p.indentedLine()) return,
            .html => if (!all_matched) try p.closeLeaf() else if (try p.htmlLine()) return,
            else => {},
        }

        // 3. Open new blocks.
        var opened = false;
        while (p.frames.items.len < max_depth) {
            const ind = p.ln.indent();
            if (ind.pos >= end) break; // rest is blank
            const para_cont = p.leaf.kind == .paragraph and !opened;
            const may_interrupt = para_cont and all_matched;

            if (ind.cols >= 4) {
                if (para_cont) break; // indented code can't interrupt a paragraph
                try p.startBlock();
                p.ln.advanceCols(4);
                p.leaf = .{ .kind = .indented, .parent = p.topBlock(), .seg_start = p.segCount(), .outer_start = @intCast(p.ln.pos) };
                try p.addSeg(p.ln.pos, end, p.ln.partial);
                p.last_content_end = @intCast(end);
                return;
            }

            const at = ind.pos;
            const c = src[at];
            switch (c) {
                '>' => {
                    try p.startBlock();
                    p.ln.advanceCols(ind.cols);
                    p.ln.bump(1);
                    p.ln.optionalSpace();
                    const b = try p.addBlock(.{ .kind = .block_quote, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(end) });
                    try p.pushFrame(.{ .block = b, .kind = .block_quote });
                    opened = true;
                    if (p.opts.callouts and try p.callout(b)) return;
                    continue;
                },
                '#' => if (try p.atxHeading(at, end)) return,
                '`', '~' => if (try p.fenceOpen(at, ind.cols, end)) return,
                '$' => if (p.opts.math and try p.mathOpen(at, end)) return,
                '<' => if (rawhtml.blockStart(src, at, end, para_cont)) |cond| {
                    try p.startBlock();
                    p.leaf = .{ .kind = .html, .parent = p.topBlock(), .seg_start = p.segCount(), .outer_start = @intCast(at), .html_cond = cond };
                    try p.addSeg(p.ln.pos, end, p.ln.partial);
                    p.last_content_end = @intCast(end);
                    if (cond <= 5 and rawhtml.blockEnds(cond, src[at..end])) try p.closeLeaf();
                    return;
                },
                '\\' => if (p.opts.math and try p.mathOpen(at, end)) return,
                ':' => {
                    if (p.opts.divs and try p.divFence(at, end)) return;
                    if (p.opts.deflists and (at + 1 >= end or scan.isSpace(src[at + 1]))) {
                        if (may_interrupt and !p.leaf.caption) {
                            try p.openDesc(at, end, ind);
                            opened = true;
                            continue;
                        }
                        if (!para_cont and p.leaf.kind != .paragraph) return p.openCaption(at, end);
                    }
                },
                '{' => if (p.opts.attributes and !para_cont) {
                    const te = scan.trimEnd(src, at, end);
                    if (attrs.isValid(src[at..te])) {
                        try p.startBlock();
                        _ = try p.addBlock(.{ .kind = .attributes, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(te), .off = @intCast(at), .len = @intCast(te - at) });
                        p.last_content_end = @intCast(end);
                        return;
                    }
                },
                else => {},
            }

            if ((c == '=' or c == '-') and may_interrupt) {
                if (setextLevel(src, at, end)) |level| {
                    if (try p.setextHeading(level, end)) return;
                }
            }
            if ((c == '-' or c == '*' or c == '_') and isThematicBreak(src, at, end)) {
                try p.startBlock();
                _ = try p.addBlock(.{ .kind = .thematic_break, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(scan.trimEnd(src, at, end)), .off = @intCast(at), .len = @intCast(scan.trimEnd(src, at, end) - at) });
                p.last_content_end = @intCast(end);
                return;
            }
            if (p.opts.tables and may_interrupt and p.segCount() - p.leaf.seg_start == 1) {
                if (try p.tableStart(at, end)) return;
            }
            if (c == '[' and p.opts.footnotes) {
                if (footnoteDefLabel(src, at, end)) |label| {
                    try p.startBlock();
                    const b = try p.addBlock(.{ .kind = .footnote_def, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(end), .aux_off = label.start, .aux_len = label.end - label.start });
                    p.ln.advanceCols(ind.cols);
                    p.ln.bump(label.end + 2 - at);
                    try p.pushFrame(.{ .block = b, .kind = .footnote_def, .indent = 4 });
                    opened = true;
                    continue;
                }
            }
            if (listMarker(src, at, end)) |mk| {
                const rest_blank = scan.isBlank(src, at + mk.width, end);
                const ok = !may_interrupt or (!rest_blank and (!mk.ordered or mk.start == 1));
                if (ok) {
                    try p.openItem(mk, ind, at, end);
                    opened = true;
                    continue;
                }
            }
            break;
        }

        // 4. Whatever remains is paragraph/table text, or a blank line.
        const cs = p.ln.contentStart();
        if (cs >= end) {
            try p.closeLeaf();
            p.closeUnmatched();
            if (!opened) {
                const top = &p.frames.items[p.frames.items.len - 1];
                if (top.kind == .list_item or top.kind == .list) top.saw_blank = true;
            }
            return;
        }
        if (p.leaf.kind == .paragraph and !opened) {
            // Continuation — lazy when containers didn't all match.
            try p.addSeg(cs, end, 0);
            p.last_content_end = @intCast(end);
            return;
        }
        if (p.leaf.kind == .table and !opened and all_matched) {
            try p.addSeg(cs, end, 0);
            p.last_content_end = @intCast(end);
            return;
        }
        try p.startBlockIn(false);
        p.leaf = .{ .kind = .paragraph, .parent = p.topBlock(), .seg_start = p.segCount(), .outer_start = @intCast(cs) };
        try p.addSeg(cs, end, 0);
        p.last_content_end = @intCast(end);
    }

    // ------------------------------------------------------- continuation

    fn matchQuote(p: *Parser) bool {
        const ind = p.ln.indent();
        if (ind.cols > 3 or ind.pos >= p.ln.end or p.src[ind.pos] != '>') return false;
        p.ln.advanceCols(ind.cols);
        p.ln.bump(1);
        p.ln.optionalSpace();
        return true;
    }

    fn matchItem(p: *Parser, f: *Frame) bool {
        const ind = p.ln.indent();
        if (ind.pos >= p.ln.end) {
            // A blank line continues an item, unless the item started empty
            // on an earlier line (an item may begin with at most one blank).
            if (!f.has_content and f.start_line != p.line_no and p.leaf.kind == .none) return false;
            p.ln.advanceCols(@min(ind.cols, f.indent));
            return true;
        }
        if (ind.cols < f.indent) return false;
        p.ln.advanceCols(f.indent);
        return true;
    }

    /// Definition bodies: continued by blank lines and lines indented past
    /// the `:` marker.
    fn matchIndent(p: *Parser, f: *Frame) bool {
        const ind = p.ln.indent();
        if (ind.pos >= p.ln.end) {
            p.ln.advanceCols(@min(ind.cols, f.indent));
            return true;
        }
        if (ind.cols < f.indent) return false;
        p.ln.advanceCols(f.indent);
        return true;
    }

    fn matchFootnote(p: *Parser) bool {
        const ind = p.ln.indent();
        if (ind.pos >= p.ln.end) return true;
        if (ind.cols < 4) return false;
        p.ln.advanceCols(4);
        return true;
    }

    // ------------------------------------------------------- leaf lines

    fn fencedLine(p: *Parser) !void {
        const src = p.src;
        const ind = p.ln.indent();
        if (ind.cols < 4 and ind.pos < p.ln.end and src[ind.pos] == p.leaf.fence_char) {
            const n = scan.runLen(src, ind.pos, p.ln.end, p.leaf.fence_char);
            if (n >= p.leaf.fence_len and scan.isBlank(src, ind.pos + n, p.ln.end)) {
                p.last_content_end = @intCast(scan.trimEnd(src, ind.pos, p.ln.end));
                return p.closeLeaf();
            }
        }
        p.ln.advanceCols(@min(ind.cols, p.leaf.fence_indent));
        try p.addSeg(p.ln.pos, p.ln.end, p.ln.partial);
        p.last_content_end = @intCast(p.ln.end);
    }

    fn mathLine(p: *Parser) !void {
        const src = p.src;
        const s = p.ln.contentStart();
        const e = scan.trimEnd(src, s, p.ln.end);
        const closer: []const u8 = if (p.leaf.fence_char == '$') "$$" else "\\]";
        if (e >= s + 2 and std.mem.eql(u8, src[e - 2 .. e], closer)) {
            const be = scan.trimEnd(src, s, e - 2);
            if (be > s) try p.addSeg(s, be, 0);
            p.last_content_end = @intCast(e);
            return p.closeLeaf();
        }
        try p.addSeg(p.ln.pos, scan.trimEnd(src, p.ln.pos, p.ln.end), p.ln.partial);
        p.last_content_end = @intCast(p.ln.end);
    }

    /// HTML block line. Returns false (after closing the block) when a blank
    /// line ends a condition 6/7 block, so the blank is processed normally.
    fn htmlLine(p: *Parser) !bool {
        const blank = p.ln.contentStart() >= p.ln.end;
        if (blank and p.leaf.html_cond >= 6) {
            try p.closeLeaf();
            return false;
        }
        try p.addSeg(p.ln.pos, p.ln.end, p.ln.partial);
        if (!blank) p.last_content_end = @intCast(p.ln.end);
        if (p.leaf.html_cond <= 5 and rawhtml.blockEnds(p.leaf.html_cond, p.src[p.ln.pos..p.ln.end])) try p.closeLeaf();
        return true;
    }

    /// Returns false when the line ends the indented block.
    fn indentedLine(p: *Parser) !bool {
        const ind = p.ln.indent();
        if (ind.pos >= p.ln.end) {
            // Blank: kept for now, trimmed at close if no code follows.
            p.ln.advanceCols(@min(ind.cols, 4));
            try p.addSeg(p.ln.pos, p.ln.end, p.ln.partial);
            return true;
        }
        if (ind.cols < 4) return false;
        p.ln.advanceCols(4);
        try p.addSeg(p.ln.pos, p.ln.end, p.ln.partial);
        p.last_content_end = @intCast(p.ln.end);
        return true;
    }

    // ------------------------------------------------------- block starts

    fn atxHeading(p: *Parser, at: usize, end: usize) !bool {
        const src = p.src;
        const level = scan.runLen(src, at, end, '#');
        if (level > 6) return false;
        const after = at + level;
        if (after < end and !scan.isSpace(src[after])) return false;
        try p.startBlock();
        const cs = scan.skipSpaces(src, after, end);
        var ce = scan.trimEnd(src, cs, end);
        var te = ce;
        while (te > cs and src[te - 1] == '#') : (te -= 1) {}
        if (te == cs) {
            ce = cs;
        } else if (te < ce and scan.isSpace(src[te - 1])) {
            ce = scan.trimEnd(src, cs, te);
        }
        var aux: Range = .{};
        if (p.opts.attributes) if (attrs.trailing(src, cs, ce)) |a| {
            aux = .{ .start = @intCast(a.start), .end = @intCast(a.end) };
            ce = scan.trimEnd(src, cs, a.start);
        };
        const seg0 = p.segCount();
        try p.addSeg(cs, ce, 0);
        const oe = scan.trimEnd(src, at, end);
        _ = try p.addBlock(.{
            .aux_off = aux.start,
            .aux_len = aux.end - aux.start,
            .kind = .heading,
            .flags = @intCast(level),
            .body = .inlines,
            .parent = p.topBlock(),
            .outer_start = @intCast(at),
            .outer_end = @intCast(oe),
            .off = @intCast(cs),
            .len = @intCast(ce - cs),
            .seg_start = seg0,
            .seg_end = p.segCount(),
        });
        p.last_content_end = @intCast(end);
        return true;
    }

    fn fenceOpen(p: *Parser, at: usize, indent: usize, end: usize) !bool {
        const src = p.src;
        const c = src[at];
        const n = scan.runLen(src, at, end, c);
        if (n < 3) return false;
        const is = scan.skipSpaces(src, at + n, end);
        const ie = scan.trimEnd(src, is, end);
        if (c == '`' and std.mem.indexOfScalar(u8, src[is..ie], '`') != null) return false;
        try p.startBlock();
        p.leaf = .{
            .kind = .fenced,
            .parent = p.topBlock(),
            .seg_start = p.segCount(),
            .outer_start = @intCast(at),
            .fence_char = c,
            .fence_len = @intCast(n),
            .fence_indent = @intCast(indent),
            .info = .{ .start = @intCast(is), .end = @intCast(ie) },
        };
        p.last_content_end = @intCast(ie);
        return true;
    }

    /// `$$` / `\[` opening display math; the body may share either fence line.
    fn mathOpen(p: *Parser, at: usize, end: usize) !bool {
        const src = p.src;
        if (at + 1 >= end) return false;
        const fence: u8 = if (src[at] == '$' and src[at + 1] == '$' and (at + 2 >= end or src[at + 2] != '$'))
            '$'
        else if (src[at] == '\\' and src[at + 1] == '[')
            '\\'
        else
            return false;
        const closer: []const u8 = if (fence == '$') "$$" else "\\]";
        const body = at + 2;
        const close = std.mem.indexOfPos(u8, src[0..end], body, closer);
        if (close) |cl| {
            if (!scan.isBlank(src, cl + 2, end)) return false; // `$$x$$ text` is inline
        } else if (fence == '\\' and !scan.isBlank(src, body, end)) {
            // `\[` is also an escaped bracket: only a bare `\[` line (or a
            // one-line `\[ … \]`) opens display math.
            return false;
        }
        try p.startBlock();
        p.leaf = .{ .kind = .math, .parent = p.topBlock(), .seg_start = p.segCount(), .outer_start = @intCast(at), .fence_char = fence };
        const be = close orelse end;
        const bs = scan.skipSpaces(src, body, be);
        const bt = scan.trimEnd(src, bs, be);
        if (bt > bs) try p.addSeg(bs, bt, 0);
        if (close) |cl| {
            p.last_content_end = @intCast(cl + 2);
            try p.closeLeaf();
        } else p.last_content_end = @intCast(end);
        return true;
    }

    /// `:::` line. A bare fence closes the innermost open div (if any); a
    /// fence with an info string opens one.
    fn divFence(p: *Parser, at: usize, end: usize) !bool {
        const src = p.src;
        const n = scan.runLen(src, at, end, ':');
        if (n < 3) return false;
        const is = scan.skipSpaces(src, at + n, end);
        const ie = scan.trimEnd(src, is, end);
        if (ie == is) {
            var fi = p.frames.items.len;
            while (fi > 1) : (fi -= 1) {
                if (p.frames.items[fi - 1].kind == .div) break;
            } else return false;
            try p.closeLeaf();
            p.last_content_end = @intCast(ie);
            while (p.frames.items.len >= fi) p.closeTop();
            p.matched = p.frames.items.len;
            return true;
        }
        if (src[is] == ':') return false;
        try p.startBlock();
        const b = try p.addBlock(.{ .kind = .div, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(ie), .off = @intCast(ie), .aux_off = @intCast(is), .aux_len = @intCast(ie - is) });
        try p.pushFrame(.{ .block = b, .kind = .div });
        p.last_content_end = @intCast(ie);
        return true;
    }

    /// `: text` with no paragraph open: a caption paragraph.
    fn openCaption(p: *Parser, at: usize, end: usize) !void {
        try p.startBlock();
        const cs = scan.skipSpaces(p.src, at + 1, end);
        p.leaf = .{ .kind = .paragraph, .caption = true, .parent = p.topBlock(), .seg_start = p.segCount(), .outer_start = @intCast(at) };
        try p.addSeg(cs, end, 0);
        p.last_content_end = @intCast(end);
    }

    /// `: definition` right after a paragraph: the paragraph's lines become
    /// terms and a definition body opens.
    fn openDesc(p: *Parser, at: usize, end: usize, ind: Line.Indent) !void {
        const src = p.src;
        const l = p.leaf;
        p.leaf.kind = .none;
        const top = p.frames.items[p.frames.items.len - 1];
        const first = p.segs.items[l.seg_start];
        const dl = if (top.kind == .def_list) top.block else blk: {
            p.markChild();
            const b = try p.addBlock(.{ .kind = .def_list, .parent = p.topBlock(), .outer_start = first.start, .outer_end = @intCast(end) });
            try p.pushFrame(.{ .block = b, .kind = .def_list });
            break :blk b;
        };
        var si = l.seg_start;
        while (si < p.segCount()) : (si += 1) {
            const seg = &p.segs.items[si];
            const te = scan.trimEnd(src, seg.start, seg.end);
            var ce = te;
            var aux: Range = .{};
            if (p.opts.attributes) if (attrs.trailing(src, seg.start, te)) |a| {
                aux = .{ .start = @intCast(a.start), .end = @intCast(a.end) };
                ce = scan.trimEnd(src, seg.start, a.start);
            };
            seg.end = @intCast(ce);
            _ = try p.addBlock(.{ .kind = .def_term, .body = .inlines, .parent = dl, .outer_start = seg.start, .outer_end = @intCast(te), .off = seg.start, .len = @intCast(ce - seg.start), .aux_off = aux.start, .aux_len = aux.end - aux.start, .seg_start = si, .seg_end = si + 1 });
        }
        p.ln.advanceCols(ind.cols);
        p.ln.bump(1);
        const after = p.ln.indent();
        const spaces: usize = if (after.pos >= end or after.cols >= 5) 1 else after.cols;
        p.ln.advanceCols(spaces);
        const b = try p.addBlock(.{ .kind = .def_desc, .parent = dl, .outer_start = @intCast(at), .outer_end = @intCast(end) });
        try p.pushFrame(.{ .block = b, .kind = .def_desc, .indent = @intCast(ind.cols + 1 + spaces) });
        p.last_content_end = @intCast(end);
    }

    /// A paragraph or table that opened inside a definition list but did not
    /// become terms: it follows the list instead. Returns the new parent.
    fn leaveDefList(p: *Parser, parent: u32) u32 {
        if (p.blocks.items[parent].kind != .def_list) return parent;
        const n = p.frames.items.len;
        if (n > 1 and p.frames.items[n - 1].block == parent) {
            _ = p.frames.pop();
            if (p.matched > p.frames.items.len) p.matched = p.frames.items.len;
        }
        return p.blocks.items[parent].parent;
    }

    fn setextHeading(p: *Parser, level: u16, end: usize) !bool {
        // Definitions at the start of the paragraph aren't heading text.
        const first = try p.takeDefs();
        if (first >= p.segCount()) {
            p.leaf.kind = .none;
            return false;
        }
        const segs = p.segs.items;
        const last = segs[segs.len - 1];
        _ = try p.addBlock(.{
            .kind = .heading,
            .flags = level | node.heading_setext,
            .body = .inlines,
            .parent = p.leaf.parent,
            .outer_start = segs[first].start,
            .outer_end = @intCast(scan.trimEnd(p.src, p.ln.start, end)),
            .off = segs[first].start,
            .len = @intCast(scan.trimEnd(p.src, last.start, last.end) - segs[first].start),
            .seg_start = first,
            .seg_end = p.segCount(),
        });
        p.leaf.kind = .none;
        p.last_content_end = @intCast(end);
        return true;
    }

    fn tableStart(p: *Parser, at: usize, end: usize) !bool {
        const src = p.src;
        if (std.mem.indexOfScalar(u8, src[at..end], '|') == null) return false;
        const align_start: u32 = @intCast(p.aligns.items.len);
        const ncols = try parseDelimiterRow(src, at, end, &p.aligns, p.gpa);
        const header = p.segs.items[p.leaf.seg_start];
        if (ncols == 0 or countCells(src, header.start, header.end) != ncols) {
            p.aligns.shrinkRetainingCapacity(align_start);
            return false;
        }
        p.leaf.kind = .table;
        p.leaf.ncols = ncols;
        p.leaf.align_start = align_start;
        p.last_content_end = @intCast(end);
        return true;
    }

    fn callout(p: *Parser, quote: u32) !bool {
        const src = p.src;
        const s = p.ln.contentStart();
        const end = p.ln.end;
        if (s + 3 >= end or src[s] != '[' or src[s + 1] != '!') return false;
        const close = std.mem.indexOfScalarPos(u8, src[0..end], s + 2, ']') orelse return false;
        const variant = node.Callout.fromName(src[s + 2 .. close]);
        if (variant == .none) return false;
        const ts = scan.skipSpaces(src, close + 1, end);
        const te = scan.trimEnd(src, ts, end);
        const b = &p.blocks.items[quote];
        b.flags = @backingInt(variant);
        b.aux_off = @intCast(ts);
        b.aux_len = @intCast(te - ts);
        p.last_content_end = @intCast(end);
        return true;
    }

    fn openItem(p: *Parser, mk: ListMarker, ind: Line.Indent, at: usize, end: usize) !void {
        const src = p.src;
        try p.closeLeaf();
        p.closeUnmatched();
        var top = &p.frames.items[p.frames.items.len - 1];
        if (top.kind == .list and (top.marker != mk.marker or top.ordered != mk.ordered)) {
            p.closeTop();
            top = &p.frames.items[p.frames.items.len - 1];
        }
        if (top.kind != .list) {
            p.markChild();
            const b = try p.addBlock(.{
                .kind = .list,
                .flags = node.list_tight | (if (mk.ordered) node.list_ordered else 0),
                .parent = p.topBlock(),
                .outer_start = @intCast(at),
                .outer_end = @intCast(end),
                .aux_off = mk.start,
                .aux_len = mk.marker,
            });
            try p.pushFrame(.{ .block = b, .kind = .list, .marker = mk.marker, .ordered = mk.ordered });
        } else if (top.saw_blank) {
            p.blocks.items[top.block].flags &= ~node.list_tight;
            top.saw_blank = false;
        }
        // An item of a top-level list: a sync point (resumed at this line's
        // start with the list restored, it gets here the same way).
        if (p.frames.items.len == 2) {
            const f = p.frames.items[1];
            if (try p.sync(.{ .pos = @intCast(p.ln.start), .kind = .item, .container = f.block, .next = @intCast(p.blocks.items.len), .frame = bare(f), .flags = p.blocks.items[f.block].flags })) return error.Rejoined;
        }
        p.frames.items[p.frames.items.len - 1].has_content = true;

        p.ln.advanceCols(ind.cols);
        p.ln.bump(mk.width);
        const after = p.ln.indent();
        var spaces: usize = undefined;
        if (after.pos >= end) {
            spaces = 1;
        } else if (after.cols >= 5) {
            spaces = 1;
            p.ln.advanceCols(1);
        } else {
            spaces = after.cols;
            p.ln.advanceCols(spaces);
        }
        const b = try p.addBlock(.{ .kind = .list_item, .parent = p.topBlock(), .outer_start = @intCast(at), .outer_end = @intCast(end) });
        try p.pushFrame(.{ .block = b, .kind = .list_item, .indent = @intCast(ind.cols + mk.width + spaces), .start_line = p.line_no });

        if (p.opts.tasklists and p.ln.partial == 0) {
            const s = p.ln.pos;
            if (s + 2 < end and src[s] == '[' and src[s + 2] == ']' and
                (src[s + 1] == ' ' or src[s + 1] == 'x' or src[s + 1] == 'X') and
                (s + 3 == end or scan.isSpace(src[s + 3])) and !scan.isBlank(src, s + 3, end))
            {
                const item = &p.blocks.items[b];
                item.flags = node.item_task | (if (src[s + 1] != ' ') node.item_checked else 0);
                item.aux_off = @intCast(s);
                item.aux_len = 3;
                p.ln.bump(3);
            }
        }
        p.last_content_end = @intCast(end);
    }

    fn frontmatter(p: *Parser) !u32 {
        const src = p.src;
        if (!std.mem.startsWith(u8, src, "---")) return 0;
        const first_end = scan.lineEnd(src, 0);
        if (!scan.isBlank(src, 3, first_end)) return 0;
        const body_start = scan.nextLine(src, first_end);
        var pos = body_start;
        const seg0 = p.segCount();
        while (pos < src.len) {
            const e = scan.lineEnd(src, pos);
            const line = src[pos..e];
            if ((std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "...")) and scan.isBlank(src, pos + 3, e)) {
                _ = try p.addBlock(.{
                    .kind = .frontmatter,
                    .body = .lines,
                    .parent = 0,
                    .outer_start = 0,
                    .outer_end = @intCast(e),
                    .off = @intCast(body_start),
                    .len = @intCast(@max(pos, body_start + 1) - 1 - body_start),
                    .seg_start = seg0,
                    .seg_end = p.segCount(),
                });
                p.last_content_end = @intCast(e);
                return @intCast(scan.nextLine(src, e));
            }
            try p.addSeg(pos, e, 0);
            pos = scan.nextLine(src, e);
        }
        p.segs.shrinkRetainingCapacity(seg0); // unterminated: ordinary markdown
        return 0;
    }

    // ------------------------------------------------------- tree plumbing

    /// Before any new block on this line: close the open leaf and containers
    /// that didn't continue, and note the new child for list looseness.
    fn startBlock(p: *Parser) !void {
        return p.startBlockIn(true);
    }

    /// `close_dl` = false for paragraphs, which may turn out to be terms.
    fn startBlockIn(p: *Parser, close_dl: bool) !void {
        try p.closeLeaf();
        p.closeUnmatched();
        // A list holds only items (a definition list only terms and bodies);
        // anything else ends it.
        while (true) {
            const k = p.frames.items[p.frames.items.len - 1].kind;
            if (k == .list or (close_dl and k == .def_list)) p.closeTop() else break;
        }
        p.markChild();
    }

    /// A child is starting in the top container. If a blank line preceded it
    /// inside a list item, the list is loose.
    fn markChild(p: *Parser) void {
        const n = p.frames.items.len;
        const top = &p.frames.items[n - 1];
        top.has_content = true;
        if (top.kind == .list_item and top.saw_blank and n >= 2) {
            const list = p.frames.items[n - 2];
            p.blocks.items[list.block].flags &= ~node.list_tight;
        }
        // The blank is now interior to this container, not trailing.
        top.saw_blank = false;
    }

    fn closeUnmatched(p: *Parser) void {
        while (p.frames.items.len > p.matched) p.closeTop();
    }

    fn closeTop(p: *Parser) void {
        const f = p.frames.pop().?;
        const b = &p.blocks.items[f.block];
        // A definition list ends where its last body ended (recorded below),
        // not at a paragraph that escaped it.
        if (f.kind != .def_list) b.outer_end = @max(b.outer_start, @min(p.last_content_end, @as(u32, @intCast(p.src.len))));
        if (b.outer_end < b.outer_start) b.outer_end = b.outer_start;
        if (f.kind == .def_desc and p.frames.items.len > 0) {
            const parent = p.frames.items[p.frames.items.len - 1];
            if (parent.kind == .def_list) p.blocks.items[parent.block].outer_end = b.outer_end;
        }
        // A trailing blank inside a closed item/list counts against the
        // enclosing list: the next sibling is "separated by a blank line".
        if (f.saw_blank and p.frames.items.len > 0) {
            const parent = &p.frames.items[p.frames.items.len - 1];
            if (parent.kind == .list or parent.kind == .list_item) parent.saw_blank = true;
        }
        if (p.matched > p.frames.items.len) p.matched = p.frames.items.len;
    }

    fn pushFrame(p: *Parser, f: Frame) !void {
        try p.frames.append(p.gpa, f);
        p.matched = p.frames.items.len;
    }

    fn topBlock(p: *Parser) u32 {
        return p.frames.items[p.frames.items.len - 1].block;
    }

    fn segCount(p: *Parser) u32 {
        return @intCast(p.segs.items.len);
    }

    fn addSeg(p: *Parser, start_in: usize, end: usize, pad: usize) !void {
        // `pad` > 0 means `start` is a partly consumed tab: skip the tab byte
        // and record its remaining columns as virtual spaces.
        const start = if (pad > 0) start_in + 1 else start_in;
        try p.segs.append(p.gpa, .{ .start = @intCast(start), .end = @intCast(@max(start, end)), .pad = @intCast(@min(pad, 255)) });
    }

    fn addBlock(p: *Parser, b: Block) !u32 {
        const idx: u32 = @intCast(p.blocks.items.len);
        try p.blocks.append(p.gpa, b);
        return idx;
    }

    /// Strip link reference definitions off the front of the open paragraph,
    /// emitting a `link_def` block for each. Returns the first seg left over.
    fn takeDefs(p: *Parser) !u32 {
        var si: u32 = p.leaf.seg_start;
        const end = p.segCount();
        while (si < end and p.src[p.segs.items[si].start] == '[') {
            const segs = p.segs.items[p.leaf.seg_start..end];
            const rel = si - p.leaf.seg_start;
            const d = link.parseDef(p.src, segs, rel) orelse break;
            try link.normalizeLabel(&p.label_buf, p.gpa, p.src, segs, d.label_si, d.label);
            try p.refs.put(p.label_buf.items, .{ .dest = d.dest, .title = d.title });
            const last = segs[d.next_seg - 1];
            _ = try p.addBlock(.{
                .kind = .link_def,
                .parent = p.leaf.parent,
                .outer_start = segs[rel].start,
                .outer_end = last.end,
                .off = d.label.start,
                .len = d.label.end - d.label.start,
                .aux_off = d.dest.start,
                .aux_len = d.dest.end - d.dest.start,
            });
            si = p.leaf.seg_start + @as(u32, @intCast(d.next_seg));
        }
        return si;
    }

    fn closeLeaf(p: *Parser) !void {
        const l = p.leaf;
        if (l.kind == .none) return;
        p.leaf.kind = .none;
        const src = p.src;
        const end = p.segCount();
        switch (l.kind) {
            .none => unreachable,
            .paragraph => {
                p.leaf = l;
                const first = if (l.caption) l.seg_start else try p.takeDefs();
                p.leaf.kind = .none;
                if (first >= end) return;
                const parent = p.leaveDefList(l.parent);
                const segs = p.segs.items;
                const last = &segs[end - 1];
                const oe = scan.trimEnd(src, last.start, last.end);
                var seg_end = end;
                var aux: Range = .{};
                if (p.opts.attributes) if (attrs.trailing(src, last.start, oe)) |a| {
                    aux = .{ .start = @intCast(a.start), .end = @intCast(a.end) };
                    last.end = @intCast(scan.trimEnd(src, last.start, a.start));
                    if (last.end == last.start and end - 1 > first) seg_end -= 1;
                };
                const cl = segs[seg_end - 1];
                const ce = scan.trimEnd(src, cl.start, cl.end);
                _ = try p.addBlock(.{
                    .kind = if (l.caption) .caption else .paragraph,
                    .body = .inlines,
                    .parent = parent,
                    .outer_start = if (l.caption) l.outer_start else segs[first].start,
                    .outer_end = @intCast(oe),
                    .off = segs[first].start,
                    .len = @intCast(ce - segs[first].start),
                    .aux_off = aux.start,
                    .aux_len = aux.end - aux.start,
                    .seg_start = first,
                    .seg_end = seg_end,
                });
            },
            .html => {
                const segs = p.segs.items[l.seg_start..end];
                const cs = segs[0].start;
                const ce = segs[segs.len - 1].end;
                _ = try p.addBlock(.{
                    .kind = .html_block,
                    .flags = l.html_cond,
                    .body = .lines,
                    .parent = l.parent,
                    .outer_start = l.outer_start,
                    .outer_end = @max(l.outer_start, @min(p.last_content_end, ce)),
                    .off = cs,
                    .len = ce - cs,
                    .seg_start = l.seg_start,
                    .seg_end = end,
                });
            },
            .fenced, .indented, .math => {
                var e = end;
                if (l.kind == .indented) {
                    while (e > l.seg_start and scan.isBlank(src, p.segs.items[e - 1].start, p.segs.items[e - 1].end)) e -= 1;
                }
                const segs = p.segs.items[l.seg_start..e];
                const cs: u32 = if (segs.len > 0) segs[0].start else l.info.end;
                const ce: u32 = if (segs.len > 0) segs[segs.len - 1].end else cs;
                const outer_end: u32 = if (l.kind == .indented) ce else @max(p.last_content_end, ce);
                var b: Block = .{
                    .kind = if (l.kind == .math) .math_block else .code_block,
                    .body = .lines,
                    .parent = l.parent,
                    .outer_start = l.outer_start,
                    .outer_end = outer_end,
                    .off = cs,
                    .len = ce - cs,
                    .seg_start = l.seg_start,
                    .seg_end = e,
                };
                switch (l.kind) {
                    .fenced => {
                        b.flags = node.code_fenced;
                        b.aux_off = l.info.start;
                        b.aux_len = l.info.end - l.info.start;
                    },
                    .indented => b.flags = node.code_indented,
                    else => b.flags = if (l.fence_char == '\\') node.math_latex | node.math_display else node.math_display,
                }
                _ = try p.addBlock(b);
            },
            .table => {
                const segs = p.segs.items[l.seg_start..end];
                const last = segs[segs.len - 1];
                _ = try p.addBlock(.{
                    .kind = .table,
                    .flags = @intCast(@min(l.ncols, std.math.maxInt(u16))),
                    .body = .table,
                    .parent = p.leaveDefList(l.parent),
                    .outer_start = segs[0].start,
                    .outer_end = @max(last.end, p.last_content_end),
                    .off = segs[0].start,
                    .len = last.end - segs[0].start,
                    .seg_start = l.seg_start,
                    .seg_end = end,
                    .extra = l.align_start,
                });
            },
        }
    }
};

// ---------------------------------------------------------------- detectors

pub const ListMarker = struct { marker: u8, ordered: bool, start: u32, width: usize };

fn listMarker(src: []const u8, at: usize, end: usize) ?ListMarker {
    const c = src[at];
    var mk: ListMarker = undefined;
    if (c == '-' or c == '+' or c == '*') {
        mk = .{ .marker = c, .ordered = false, .start = 0, .width = 1 };
    } else if (scan.isDigit(c)) {
        var i = at;
        var num: u32 = 0;
        while (i < end and scan.isDigit(src[i]) and i - at < 9) : (i += 1) num = num * 10 + (src[i] - '0');
        if (i >= end or (src[i] != '.' and src[i] != ')')) return null;
        mk = .{ .marker = src[i], .ordered = true, .start = num, .width = i + 1 - at };
    } else return null;
    const after = at + mk.width;
    if (after < end and !scan.isSpace(src[after])) return null;
    return mk;
}

fn isThematicBreak(src: []const u8, at: usize, end: usize) bool {
    const ch = src[at];
    var n: usize = 0;
    for (src[at..end]) |c| {
        if (c == ch) {
            n += 1;
        } else if (!scan.isSpace(c)) return false;
    }
    return n >= 3;
}

fn setextLevel(src: []const u8, at: usize, end: usize) ?u16 {
    const c = src[at];
    const n = scan.runLen(src, at, end, c);
    if (!scan.isBlank(src, at + n, end)) return null;
    return if (c == '=') 1 else 2;
}

fn footnoteDefLabel(src: []const u8, at: usize, end: usize) ?Range {
    if (at + 3 >= end or src[at + 1] != '^') return null;
    var i = at + 2;
    while (i < end and i - at < link.max_label) : (i += 1) {
        const c = src[i];
        if (c == ']') break;
        if (scan.isWs(c) or c == '[') return null;
    }
    if (i >= end or i == at + 2 or i + 1 >= end or src[i + 1] != ':') return null;
    return .{ .start = @intCast(at + 2), .end = @intCast(i) };
}

/// Trim a table row to its cell area: whitespace and one leading and one
/// trailing (unescaped) pipe removed.
pub fn rowBounds(src: []const u8, s: usize, e: usize) struct { start: usize, end: usize } {
    var i = scan.skipSpaces(src, s, e);
    var j = scan.trimEnd(src, i, e);
    if (i < j and src[i] == '|') i += 1;
    if (j > i and src[j - 1] == '|' and !(j - 1 > i and src[j - 2] == '\\')) j -= 1;
    return .{ .start = i, .end = j };
}

/// Iterate the cells of a row: each call returns the next cell's raw range.
pub const CellIter = struct {
    src: []const u8,
    pos: usize,
    end: usize,
    done: bool = false,

    pub fn init(src: []const u8, s: usize, e: usize) CellIter {
        const b = rowBounds(src, s, e);
        return .{ .src = src, .pos = b.start, .end = b.end };
    }

    pub fn next(it: *CellIter) ?Range {
        if (it.done) return null;
        const s = it.pos;
        var i = s;
        while (i < it.end) : (i += 1) {
            if (it.src[i] == '\\' and i + 1 < it.end) {
                i += 1;
            } else if (it.src[i] == '|') break;
        }
        if (i >= it.end) it.done = true;
        it.pos = i + 1;
        return .{ .start = @intCast(s), .end = @intCast(@min(i, it.end)) };
    }
};

fn countCells(src: []const u8, s: usize, e: usize) usize {
    var it = CellIter.init(src, s, e);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn parseDelimiterRow(src: []const u8, s: usize, e: usize, out: *std.ArrayList(node.Align), gpa: Allocator) !u32 {
    var it = CellIter.init(src, s, e);
    var n: u32 = 0;
    while (it.next()) |cell| {
        const cs = scan.skipSpaces(src, cell.start, cell.end);
        const ce = scan.trimEnd(src, cs, cell.end);
        if (ce <= cs) return 0;
        const left = src[cs] == ':';
        const right = src[ce - 1] == ':';
        const ds = cs + @intFromBool(left);
        const de = ce - @intFromBool(right and ce - 1 > cs);
        if (de <= ds) return 0;
        for (src[ds..de]) |c| if (c != '-') return 0;
        try out.append(gpa, if (left and right) .center else if (right) .right else if (left) .left else .none);
        n += 1;
    }
    return n;
}
