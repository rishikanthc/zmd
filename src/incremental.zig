//! Edits and what they changed: the contract between `Document.edit` and the
//! editors built on it.
//!
//! An edit replaces `del` bytes at `off` with `ins` bytes. Its `Change`
//! names the slice of the node array that was re-parsed: nodes
//! `[node_start, old_node_end)` of the previous parse became
//! `[node_start, new_node_end)`, covering source bytes `[byte_start,
//! old_byte_end)` before the edit and `[byte_start, new_byte_end)` after it.
//! Everything outside that slice is the previous parse moved by the edit
//! (see `Shift`), except where the slice joins the rest: the document
//! node's length, the container the slice sits in (`container`: its length,
//! flags and `next`), and the `next` link of the sibling just before. A
//! change is a run of whole sibling blocks: top-level blocks, or the
//! children of one top-level list, quote, div or footnote.
//!
//! `check` verifies a change against a fresh parse. The fuzzer
//! (bench/fuzz_edit.zig) and the tests run it after every edit.

const std = @import("std");
const node = @import("node.zig");

const Node = node.Node;
const none = node.none;

pub const Edit = struct { off: u32, del: u32, ins: u32 };

/// What an edit re-parsed. ABI: mirrored as `ZmdChange` in include/zmd.h.
pub const Change = extern struct {
    node_start: u32,
    old_node_end: u32,
    new_node_end: u32,
    byte_start: u32,
    old_byte_end: u32,
    new_byte_end: u32,
    /// The top-level list, quote, div or footnote the change sits in (its
    /// length, flags and `next` may change: restyle its markup too), or
    /// none.
    container: u32 = none,
    /// 1 when the whole document was re-parsed.
    full: u32,

    /// The whole document, re-parsed: what `setText` and `setOptions` report.
    pub fn whole(old_nodes: usize, old_len: usize, new_nodes: usize, new_len: usize) Change {
        return .{
            .node_start = 0,
            .old_node_end = @intCast(old_nodes),
            .new_node_end = @intCast(new_nodes),
            .byte_start = 0,
            .old_byte_end = @intCast(old_len),
            .new_byte_end = @intCast(new_len),
            .container = none,
            .full = 1,
        };
    }

    /// How the nodes after the change moved.
    pub fn shift(c: Change) Shift {
        return .{
            .byte_end = c.old_byte_end,
            .bytes = @as(i64, c.new_byte_end) - c.old_byte_end,
            .node_end = c.old_node_end,
            .nodes = @as(i64, c.new_node_end) - c.old_node_end,
        };
    }
};

/// How an edit moves what lies after it: source offsets at or past
/// `byte_end` (in the old text) move by `bytes`, node indices at or past
/// `node_end` (in the old array) move by `nodes`.
///
/// Each offset moves by where it points, not by where its node is: a
/// reference link's destination points at its definition, which may sit on
/// the other side of the edit.
pub const Shift = struct {
    byte_end: u32,
    bytes: i64,
    node_end: u32,
    nodes: i64,

    pub fn offset(s: Shift, x: u32) u32 {
        return if (x >= s.byte_end) @intCast(@as(i64, x) + s.bytes) else x;
    }

    pub fn index(s: Shift, i: u32) u32 {
        return if (i != none and i >= s.node_end) @intCast(@as(i64, i) + s.nodes) else i;
    }

    pub fn apply(s: Shift, n: Node) Node {
        var m = n;
        m.parent = s.index(n.parent);
        m.next = s.index(n.next);
        m.off = s.offset(n.off);
        m.outer_off = s.offset(n.outer_off);
        // A list's aux_off is its start number, not an offset.
        if (n.kind != .list) m.aux_off = s.offset(n.aux_off);
        return m;
    }
};

pub const Mismatch = struct {
    what: []const u8,
    /// Node index in the new parse, or `none`.
    index: u32 = none,
};

/// Verify an edit: `new` must equal `fresh` (a full parse of the edited
/// text), `change` must be consistent with the edit, and every node outside
/// the change must be the corresponding `old` node, shifted.
pub fn check(old: []const Node, old_len: usize, new: []const Node, new_len: usize, fresh: []const Node, edit: Edit, change: Change) ?Mismatch {
    if (new.len != fresh.len) return .{ .what = "node count differs from a full parse" };
    for (new, fresh, 0..) |a, b, i| {
        if (!std.meta.eql(a, b)) return .{ .what = "node differs from a full parse", .index = @intCast(i) };
    }

    const c = change;
    if (!(c.node_start <= c.old_node_end and c.old_node_end <= old.len)) return .{ .what = "old node range out of bounds" };
    if (!(c.node_start <= c.new_node_end and c.new_node_end <= new.len)) return .{ .what = "new node range out of bounds" };
    if (old.len - c.old_node_end != new.len - c.new_node_end) return .{ .what = "node tails differ in length" };
    if (!(c.byte_start <= c.old_byte_end and c.old_byte_end <= old_len)) return .{ .what = "old byte range out of bounds" };
    if (!(c.byte_start <= c.new_byte_end and c.new_byte_end <= new_len)) return .{ .what = "new byte range out of bounds" };
    if (c.byte_start > edit.off) return .{ .what = "change starts after the edit" };
    if (c.old_byte_end < edit.off + edit.del or c.new_byte_end < edit.off + edit.ins)
        return .{ .what = "change ends before the edit" };
    if (old_len - c.old_byte_end != new_len - c.new_byte_end) return .{ .what = "byte tails differ in length" };
    if (c.full != 0) {
        if (c.node_start != 0 or c.old_node_end != old.len or c.new_node_end != new.len or
            c.byte_start != 0 or c.old_byte_end != old_len or c.new_byte_end != new_len)
            return .{ .what = "a full change must cover the whole document" };
        return null;
    }
    if (c.node_start == 0) return .{ .what = "a partial change can't replace the document node" };
    if (c.container != none and c.container >= c.node_start) return .{ .what = "the container must come before the change" };

    const s = c.shift();
    for (1..c.node_start) |i| {
        var want = s.apply(old[i]);
        if (i == c.container) {
            want.outer_len = new[i].outer_len;
            want.flags = new[i].flags;
            want.next = new[i].next;
        } else if (old[i].next == none or old[i].next >= c.node_start) {
            // the sibling before the change links into it
            want.next = new[i].next;
        }
        if (!std.meta.eql(want, new[i])) return .{ .what = "node before the change was not kept", .index = @intCast(i) };
    }
    for (c.old_node_end..old.len) |i| {
        const j = s.index(@intCast(i));
        if (!std.meta.eql(s.apply(old[i]), new[j])) return .{ .what = "node after the change was not kept, shifted", .index = j };
    }
    return null;
}
