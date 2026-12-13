//! The parser: Markdown source → the flat node array (see node.zig).
//!
//! Two linear phases: blocks (syntax/block.zig) then inlines
//! (syntax/inline.zig), stitched into one pre-order array by a Builder.
//! `Parser` keeps its scratch buffers between calls; `Document` owns a
//! source buffer, its parse and a parser — the unit editors (and the C
//! API) hold on to.

const std = @import("std");
const node = @import("node.zig");
const html = @import("html.zig");
const link = @import("syntax/link.zig");
const block = @import("syntax/block.zig");
const inl = @import("syntax/inline.zig");
const Builder = @import("syntax/builder.zig").Builder;
const scan = @import("syntax/scan.zig");
const attrs = @import("syntax/attrs.zig");
const builtin = @import("builtin");
const Change = @import("incremental.zig").Change;
const Shift = @import("incremental.zig").Shift;
const Sync = block.Parser.Sync;

const Node = node.Node;
const Options = node.Options;
const none = node.none;

pub const Error = std.mem.Allocator.Error || error{InputTooLarge};

pub const Parser = struct {
    gpa: std.mem.Allocator,
    refs: link.RefMap,
    blocks: block.Parser,
    inlines: inl.Parser,
    stack: std.ArrayList(Builder.Frame) = .empty,
    /// The node each block of the last emit became.
    block_node: std.ArrayList(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator) Parser {
        return .{
            .gpa = gpa,
            .refs = .init(gpa),
            .blocks = .{ .gpa = gpa, .refs = undefined },
            .inlines = .{ .gpa = gpa, .refs = undefined },
        };
    }

    pub fn deinit(p: *Parser) void {
        p.refs.deinit();
        p.blocks.deinit();
        p.inlines.deinit();
        p.stack.deinit(p.gpa);
        p.block_node.deinit(p.gpa);
    }

    /// Parse `src`, replacing the contents of `out` with its node array.
    /// `out` grows with the parser's allocator, so it must use the same one.
    pub fn parse(p: *Parser, src: []const u8, opts: Options, out: *std.ArrayList(Node)) Error!void {
        if (src.len >= std.math.maxInt(u32)) return error.InputTooLarge;
        p.refs.reset();
        p.blocks.refs = &p.refs;
        p.inlines.refs = &p.refs;
        try p.blocks.run(src, opts);
        out.clearRetainingCapacity();
        try out.ensureTotalCapacity(p.gpa, src.len / 6 + 16);
        try p.emit(src, opts, out);
    }

    /// Turn the block pass's blocks into nodes (inlines parsed), appended to
    /// `out`. After a full run that is the whole parse; after a resumed run,
    /// a document node followed by the re-parsed region.
    fn emit(p: *Parser, src: []const u8, opts: Options, out: *std.ArrayList(Node)) Error!void {
        p.inlines.configure(src, opts);
        var b: Builder = .{ .gpa = p.gpa, .nodes = out, .stack = p.stack };
        defer p.stack = b.stack;
        b.stack.clearRetainingCapacity();

        const blocks = p.blocks.blocks.items;
        const segs = p.blocks.segs.items;
        p.block_node.clearRetainingCapacity();
        try p.block_node.ensureTotalCapacity(p.gpa, blocks.len);
        for (blocks, 0..) |blk, bi| {
            if (bi > 0) {
                while (b.top().block != blk.parent) _ = b.pop();
            }
            const idx = try b.add(.{
                .kind = blk.kind,
                .flags = blk.flags,
                .off = blk.off,
                .len = blk.len,
                .outer_off = blk.outer_start,
                .outer_len = blk.outer_end -| blk.outer_start,
                .aux_off = blk.aux_off,
                .aux_len = blk.aux_len,
            });
            p.block_node.appendAssumeCapacity(idx);
            try b.push(idx, @intCast(bi));
            const body = segs[blk.seg_start..blk.seg_end];
            switch (blk.body) {
                .none => {},
                .inlines => try p.inlines.parse(&b, body),
                .lines => for (body) |s| try b.text(s.start, s.end, s.pad),
                .table => try p.table(&b, blk, body),
            }
        }
    }

    fn table(p: *Parser, b: *Builder, blk: block.Block, rows: []const link.Seg) !void {
        const src = p.blocks.src;
        const ncols = blk.flags;
        const aligns = p.blocks.aligns.items[blk.extra..][0..ncols];
        const use_attrs = p.blocks.opts.attributes;
        for (rows, 0..) |row, ri| {
            // `| a | b | {.class}`: attributes after the last pipe belong to the row.
            var row_end = row.end;
            var row_aux: link.Range = .{};
            if (use_attrs) if (attrs.trailing(src, row.start, row.end)) |ra| {
                const before = scan.trimEnd(src, row.start, ra.start);
                if (before > row.start and src[before - 1] == '|') {
                    row_aux = .{ .start = @intCast(ra.start), .end = @intCast(ra.end) };
                    row_end = @intCast(before);
                }
            };
            const r = try b.add(.{ .kind = .table_row, .flags = if (ri == 0) node.row_header else 0, .off = row.start, .len = row.end - row.start, .outer_off = row.start, .outer_len = row.end - row.start, .aux_off = row_aux.start, .aux_len = row_aux.end - row_aux.start });
            try b.push(r, none);
            var it = block.CellIter.init(src, row.start, row_end);
            for (aligns) |a| {
                const cell = it.next() orelse link.Range{ .start = row_end, .end = row_end };
                const cs = scan.skipSpaces(src, cell.start, cell.end);
                var ce = scan.trimEnd(src, cs, cell.end);
                var aux: link.Range = .{};
                if (use_attrs) if (attrs.trailing(src, cs, ce)) |ca| {
                    aux = .{ .start = @intCast(ca.start), .end = @intCast(ca.end) };
                    ce = scan.trimEnd(src, cs, ca.start);
                };
                const c = try b.add(.{ .kind = .table_cell, .flags = @backingInt(a), .off = @intCast(cs), .len = @intCast(ce - cs), .outer_off = cell.start, .outer_len = cell.end - cell.start, .aux_off = aux.start, .aux_len = aux.end - aux.start });
                if (ce > cs) {
                    try b.push(c, none);
                    const one = [_]link.Seg{.{ .start = @intCast(cs), .end = @intCast(ce) }};
                    try p.inlines.parse(b, &one);
                    _ = b.pop();
                }
            }
            _ = b.pop();
        }
    }
};

/// Parse and render to HTML in one call.
pub fn toHtml(gpa: std.mem.Allocator, src: []const u8, opts: Options) Error![]u8 {
    var p = Parser.init(gpa);
    defer p.deinit();
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    try p.parse(src, opts, &nodes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try html.render(gpa, &out, src, nodes.items);
    return out.toOwnedSlice(gpa);
}

/// Owns a source buffer, its parse, and a reusable parser. Editors replace
/// the text (or splice an edit) and read the new node array, and every
/// mutation reports what it re-parsed (`Change`, see incremental.zig).
///
/// An edit re-parses incrementally, between sync points (syntax/block.zig
/// `Sync`): from the last one before the edit (with the list, quote, div or
/// footnote open there restored) until the new parse reaches one the old
/// parse also had, in the same state. The nodes in between are replaced;
/// the ones after are moved (`Shift`); the container around them gets its
/// new length. An edit within the frontmatter re-parses just it, if it
/// still closes on the same line. Two things are not local and take a full
/// parse: link reference definitions in the re-parsed region (links
/// anywhere may use them) and frontmatter that might be opening or closing.
pub const Document = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    parser: Parser,
    src: std.ArrayList(u8) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    /// What the last mutation re-parsed.
    last_change: Change = Change.whole(0, 0, 0, 0),
    /// Sync points of the current parse, in source order; `container` and
    /// `next` are node indices.
    syncs: std.ArrayList(Sync) = .empty,
    /// Re-parse every incremental edit in full too and panic on a
    /// difference. On in debug builds (so in the unit tests).
    verify: bool = builtin.mode == .debug,
    scratch: std.ArrayList(Node) = .empty,

    pub fn create(gpa: std.mem.Allocator, text: []const u8, opts: Options) Error!*Document {
        const d = try gpa.create(Document);
        d.* = .{ .gpa = gpa, .opts = opts, .parser = .init(gpa) };
        errdefer d.destroy();
        _ = try d.setText(text);
        return d;
    }

    pub fn destroy(d: *Document) void {
        d.parser.deinit();
        d.src.deinit(d.gpa);
        d.nodes.deinit(d.gpa);
        d.syncs.deinit(d.gpa);
        d.scratch.deinit(d.gpa);
        d.gpa.destroy(d);
    }

    pub fn setText(d: *Document, text: []const u8) Error!Change {
        const old_nodes = d.nodes.items.len;
        const old_len = d.src.items.len;
        d.src.clearRetainingCapacity();
        try d.src.appendSlice(d.gpa, text);
        return d.reparse(old_nodes, old_len);
    }

    /// Replace `del` bytes at `off` with `ins` (clamped) and re-parse what
    /// the edit can have changed.
    pub fn edit(d: *Document, off_in: usize, del_in: usize, ins: []const u8) Error!Change {
        const old_nodes = d.nodes.items.len;
        const old_len = d.src.items.len;
        const off = @min(off_in, old_len);
        const del = @min(del_in, old_len - off);
        if (old_len - del + ins.len >= std.math.maxInt(u32)) return error.InputTooLarge;
        const restart = d.restartPoint(off);
        const in_front = d.frontmatterEnd(off + del);
        try d.src.replaceRange(d.gpa, off, del, ins);
        if (in_front) |e| {
            if (try d.frontmatterEdit(e, @as(i64, @intCast(ins.len)) - @as(i64, @intCast(del)))) |c| {
                d.last_change = c;
                if (d.verify) try d.verifyParse();
                return c;
            }
        }
        if (restart) |ri| {
            if (try d.partial(ri, @intCast(off), @intCast(del), @intCast(ins.len))) |c| {
                d.last_change = c;
                if (d.verify) try d.verifyParse();
                return c;
            }
        }
        return d.reparse(old_nodes, old_len);
    }

    pub fn setOptions(d: *Document, opts: Options) Error!Change {
        d.opts = opts;
        return d.reparse(d.nodes.items.len, d.src.items.len);
    }

    fn reparse(d: *Document, old_nodes: usize, old_len: usize) Error!Change {
        const p = &d.parser;
        try p.parse(d.src.items, d.opts, &d.nodes);
        d.syncs.clearRetainingCapacity();
        try d.syncs.ensureTotalCapacity(d.gpa, p.blocks.syncs.items.len);
        const n: u32 = @intCast(d.nodes.items.len);
        for (p.blocks.syncs.items) |s| {
            var t = s;
            if (s.container != none) t.container = p.block_node.items[s.container];
            t.next = if (s.next < p.block_node.items.len) p.block_node.items[s.next] else n;
            d.syncs.appendAssumeCapacity(t);
        }
        d.last_change = Change.whole(old_nodes, old_len, d.nodes.items.len, d.src.items.len);
        return d.last_change;
    }

    /// The sync point to re-parse from for an edit at `off` (an index into
    /// `syncs`, decided on the text before the edit), or null for a full
    /// parse. An item point needs its whole line untouched: the marker there
    /// is what made it an item.
    fn restartPoint(d: *const Document, off: usize) ?usize {
        const syncs = d.syncs.items;
        const src = d.src.items;
        var lo: usize = 0;
        var hi = syncs.len;
        while (lo < hi) { // first point past `off`
            const mid = (lo + hi) / 2;
            if (syncs[mid].pos <= off) lo = mid + 1 else hi = mid;
        }
        var i = lo;
        while (i > 0) : (i -= 1) {
            const s = syncs[i - 1];
            switch (s.kind) {
                .clean, .line => {
                    // A line starting at `off` itself may not survive the
                    // edit: after a lone `\r`, an inserted `\n` joins it.
                    if (s.pos == off and off > 0 and src[off - 1] == '\r') continue;
                    // From the start, a re-parse is a full parse.
                    return if (s.pos == 0) null else i - 1;
                },
                .item => {
                    const e = scan.lineEnd(src, s.pos);
                    if (e < src.len and scan.nextLine(src, e) <= off) return i - 1;
                },
            }
        }
        return null;
    }

    /// Re-parse from sync point `ri` after the text changed at `off` (`del`
    /// bytes out, `ins` in). Null when the region needs a full parse.
    fn partial(d: *Document, ri: usize, off: u32, del: u32, ins: u32) Error!?Change {
        const p = &d.parser;
        const src = d.src.items;
        const delta = @as(i64, ins) - del;
        // Frontmatter is decided by looking ahead from the first byte: an
        // opener with no closer may have just gained one, anywhere.
        if (d.opts.frontmatter and std.mem.startsWith(u8, src, "---") and
            (d.nodes.items.len < 2 or d.nodes.items[1].kind != .frontmatter)) return null;

        const nodes = d.nodes.items;
        const old_len: u32 = @intCast(nodes.len);
        const from = d.syncs.items[ri];
        // Inside a container, it is restored as block 1, as it was there.
        const cn: u32 = from.container; // none at a clean point
        var res: block.Parser.Resume = .{ .from = from, .old = &.{}, .delta = delta };
        if (cn != none) {
            const c = nodes[cn];
            res.container = .{ .kind = c.kind, .flags = from.flags, .parent = 0, .outer_start = c.outer_off, .outer_end = c.outer_off, .off = c.off, .len = c.len, .aux_off = c.aux_off, .aux_len = c.aux_len };
            res.container_node = cn;
        }
        const later = lowerBound(d.syncs.items, off + del);
        res.old = d.syncs.items[later..];

        p.blocks.refs = &p.refs;
        p.inlines.refs = &p.refs;
        const stop = try p.blocks.runFrom(src, d.opts, res);
        const rejoined = p.blocks.stop;
        const old_stop: u32 = @intCast(@as(i64, stop) - delta);
        for (p.blocks.blocks.items[1..]) |b| if (b.kind == .link_def) return null;
        // The old nodes for the region.
        const n0 = from.next;
        const si: usize = if (rejoined) |r| later + r.index else d.syncs.items.len; // first old point kept
        const n1: u32 = if (rejoined != null) d.syncs.items[si].next else old_len;
        for (nodes[n0..n1]) |n| if (n.kind == .link_def) return null;

        // Definitions past the region moved; the region's links need them
        // where they are now.
        if (delta != 0) p.refs.shift(old_stop, delta);
        d.scratch.clearRetainingCapacity();
        try p.emit(src, d.opts, &d.scratch);
        // The region's own document node (and restored container) first.
        const base: u32 = if (cn != none) 2 else 1;
        const fresh = d.scratch.items[base..];
        const k: u32 = @intCast(fresh.len);
        const dn = @as(i64, k) - (n1 - n0);
        const g = struct {
            fn f(i: u32, b: u32, start: u32, c: u32) u32 {
                if (i == none) return none;
                if (i == 0) return 0;
                if (b == 2 and i == 1) return c;
                return start + i - b;
            }
        }.f;
        // The first old node after the region, where it lands, and whose child.
        const tail: u32 = if (n1 < old_len) @intCast(@as(i64, n1) + dn) else none;
        const tail_parent: u32 = if (n1 < old_len) nodes[n1].parent else none;
        // Still open where the run stopped: the container goes on in the tail.
        const open = cn != none and rejoined != null and rejoined.?.index < res.old.len and res.old[rejoined.?.index].kind != .clean;

        // Region nodes, renumbered into place.
        const first_local = d.scratch.items[base - 1]; // the restored container (when there is one)
        for (fresh) |*n| {
            n.parent = g(n.parent, base, n0, cn);
            n.next = g(n.next, base, n0, cn);
        }
        // Links across the region's edges, at each level that spans it.
        if (cn != none) {
            const scr = d.scratch.items;
            // the container's children: the region's first, the one before it, the last
            const first_child: u32 = if (scr.len > 2 and scr[2].parent == cn) n0 else none;
            const after_child: u32 = if (tail_parent == cn) tail else none;
            const prev = prevSibling(nodes, n0, cn);
            if (prev != none) nodes[prev].next = if (first_child != none) first_child else after_child;
            if (first_child != none) {
                var x = first_child;
                while (fresh[x - n0].next != none) x = fresh[x - n0].next;
                fresh[x - n0].next = after_child;
            }
            const c = &nodes[cn];
            if (open) {
                // Its flags are the old ones (the states matched where the run
                // stopped); its end moved with the edit, or is where its
                // content now ends if nothing came after.
                const end_old = c.outer_off + c.outer_len;
                const end_new: u32 = if (end_old >= old_stop) @intCast(@as(i64, end_old) + delta) else @max(c.outer_off, rejoined.?.lce);
                c.outer_len = end_new - c.outer_off;
                c.next = if (c.next == none) none else @intCast(@as(i64, c.next) + dn);
            } else {
                // It closed in the region: its end and flags are the run's,
                // and the blocks after it (region, then tail) follow it.
                c.outer_len = first_local.outer_len;
                c.flags = first_local.flags;
                const after_top: u32 = if (tail_parent == 0) tail else none;
                c.next = if (first_local.next != none) g(first_local.next, base, n0, cn) else after_top;
                if (c.next != none and c.next != after_top) {
                    var x = c.next;
                    while (fresh[x - n0].next != none) x = fresh[x - n0].next;
                    fresh[x - n0].next = after_top;
                }
            }
        } else {
            const after_top: u32 = if (tail_parent == 0) tail else none;
            const prev = prevSibling(nodes, n0, 0);
            if (prev != none) nodes[prev].next = if (k > 0) n0 else after_top;
            if (k > 0) {
                var x = n0;
                while (fresh[x - n0].next != none) x = fresh[x - n0].next;
                fresh[x - n0].next = after_top;
            }
        }

        // A reference link before the region may point past it.
        if (delta != 0 and p.refs.count() > 0) {
            for (nodes[1..n0]) |*n| if ((n.kind == .link or n.kind == .image) and n.aux_off >= old_stop) {
                n.aux_off = @intCast(@as(i64, n.aux_off) + delta);
            };
        }
        try d.nodes.replaceRange(d.gpa, n0, n1 - n0, fresh);
        const shift: Shift = .{ .byte_end = old_stop, .bytes = delta, .node_end = n1, .nodes = dn };
        if (delta != 0 or dn != 0) {
            for (d.nodes.items[n0 + k ..]) |*n| n.* = shift.apply(n.*);
        }
        d.nodes.items[0].len = @intCast(src.len);
        d.nodes.items[0].outer_len = @intCast(src.len);

        // Sync points: the region's (renumbered), then the old ones moved.
        const region = p.blocks.syncs.items;
        const bn = p.block_node.items;
        for (region) |*s| {
            if (s.container != none) s.container = g(bn[s.container], base, n0, cn);
            s.next = if (s.next < bn.len) g(bn[s.next], base, n0, cn) else n0 + k;
        }
        const lce_stop: u32 = if (rejoined) |r| r.lce else 0;
        for (d.syncs.items[si..]) |*s| {
            s.pos = @intCast(@as(i64, s.pos) + delta);
            s.next = shift.index(s.next);
            s.container = shift.index(s.container);
            if (s.kind == .line) s.lce = if (s.lce >= old_stop) @intCast(@as(i64, s.lce) + delta) else @max(d.nodes.items[s.container].outer_off, lce_stop);
        }
        try d.syncs.replaceRange(d.gpa, ri, si - ri, region);

        return .{ .node_start = n0, .old_node_end = n1, .new_node_end = n0 + k, .byte_start = from.pos, .old_byte_end = old_stop, .new_byte_end = stop, .container = cn, .full = 0 };
    }

    /// The end of the frontmatter's closing line (before its line break) if
    /// the document has frontmatter and an edit ending at `end` stays within
    /// it, or null.
    fn frontmatterEnd(d: *const Document, end: usize) ?u32 {
        const nodes = d.nodes.items;
        if (!d.opts.frontmatter or nodes.len < 2 or nodes[1].kind != .frontmatter) return null;
        const e = nodes[1].outer_off + nodes[1].outer_len;
        return if (end <= e) e else null;
    }

    /// Re-parse the frontmatter alone after an edit within it (its closing
    /// line ended at `old_e`; the text moved by `delta`). It is its lines,
    /// one `text` each, and nothing after it depends on them: if it still
    /// closes on the same line, that is all that changed. Null otherwise.
    fn frontmatterEdit(d: *Document, old_e: u32, delta: i64) Error!?Change {
        const src = d.src.items;
        const new_e: u32 = @intCast(@as(i64, old_e) + delta);
        // Where it closes now (mirrors block.Parser.frontmatter).
        if (!std.mem.startsWith(u8, src, "---")) return null;
        const first_end = scan.lineEnd(src, 0);
        if (!scan.isBlank(src, 3, first_end)) return null;
        const body_start = scan.nextLine(src, first_end);
        var pos = body_start;
        var lines: u32 = 0;
        const close: usize = while (pos < src.len) {
            const e = scan.lineEnd(src, pos);
            const line = src[pos..e];
            if ((std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "...")) and scan.isBlank(src, pos + 3, e)) {
                if (e != new_e) return null;
                break pos;
            }
            lines += 1;
            pos = scan.nextLine(src, e);
        } else return null;

        const nodes = d.nodes.items;
        const old_len: u32 = @intCast(nodes.len);
        const fm = nodes[1];
        const old_end: u32 = if (fm.next != none) fm.next else old_len; // first node after its lines
        const new_end: u32 = 2 + lines;
        const dn = @as(i64, new_end) - old_end;
        const shift: Shift = .{ .byte_end = old_e, .bytes = delta, .node_end = old_end, .nodes = dn };

        // The frontmatter and its lines, built as the parser would.
        d.scratch.clearRetainingCapacity();
        try d.scratch.ensureTotalCapacity(d.gpa, new_end - 1);
        d.scratch.appendAssumeCapacity(.{
            .kind = .frontmatter,
            .parent = 0,
            .next = shift.index(fm.next),
            .off = @intCast(body_start),
            .len = @intCast(@max(close, body_start + 1) - 1 - body_start),
            .outer_off = 0,
            .outer_len = new_e,
        });
        pos = body_start;
        var i: u32 = 2;
        while (i < new_end) : (i += 1) {
            const e = scan.lineEnd(src, pos);
            d.scratch.appendAssumeCapacity(.{ .kind = .text, .parent = 1, .next = if (i + 1 < new_end) i + 1 else none, .off = @intCast(pos), .len = @intCast(e - pos), .outer_off = @intCast(pos), .outer_len = @intCast(e - pos) });
            pos = scan.nextLine(src, e);
        }

        try d.nodes.replaceRange(d.gpa, 1, old_end - 1, d.scratch.items);
        if (delta != 0 or dn != 0) {
            for (d.nodes.items[new_end..]) |*n| n.* = shift.apply(n.*);
            for (d.syncs.items) |*s| {
                s.pos = shift.offset(s.pos);
                s.next = shift.index(s.next);
                s.container = shift.index(s.container);
                if (s.kind == .line) s.lce = shift.offset(s.lce);
            }
        }
        if (delta != 0) d.parser.refs.shift(old_e, delta);
        d.nodes.items[0].len = @intCast(src.len);
        d.nodes.items[0].outer_len = @intCast(src.len);
        return .{ .node_start = 1, .old_node_end = old_end, .new_node_end = new_end, .byte_start = 0, .old_byte_end = old_e, .new_byte_end = new_e, .full = 0 };
    }

    /// Debug check: the incremental parse must equal a full one.
    fn verifyParse(d: *Document) Error!void {
        const f = try Document.create(d.gpa, d.src.items, d.opts);
        defer f.destroy();
        const same = std.mem.eql(u8, std.mem.sliceAsBytes(f.nodes.items), std.mem.sliceAsBytes(d.nodes.items));
        var syncs_same = f.syncs.items.len == d.syncs.items.len;
        if (syncs_same) for (f.syncs.items, d.syncs.items) |x, y| {
            if (!std.meta.eql(x, y)) syncs_same = false;
        };
        if (!syncs_same) {
            for (f.syncs.items, 0..) |x, i| {
                const y: ?Sync = if (i < d.syncs.items.len) d.syncs.items[i] else null;
                if (y == null or !std.meta.eql(x, y.?)) std.debug.print("sync {d}: full {any}\n         incr {any}\n", .{ i, x, y });
            }
        }
        if (!same or !syncs_same) std.debug.panic("zmd: incremental parse differs from a full parse (nodes {}, sync points {}); change {any}", .{ same, syncs_same, d.last_change });
    }

    pub fn renderHtml(d: *const Document, gpa: std.mem.Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try html.render(gpa, &out, d.src.items, d.nodes.items);
        return out.toOwnedSlice(gpa);
    }
};

/// First sync point at or after `x`.
fn lowerBound(xs: []const Sync, x: u32) usize {
    var lo: usize = 0;
    var hi = xs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (xs[mid].pos < x) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The child of `parent` just before node `at` (pre-order), or none.
fn prevSibling(nodes: []const Node, at: u32, parent: u32) u32 {
    var i = at - 1;
    if (i == parent) return none;
    while (nodes[i].parent != parent) i = nodes[i].parent;
    return i;
}
