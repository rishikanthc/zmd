//! Structural invariants of a parse, shared by the tests and the fuzzer.

const std = @import("std");
const node = @import("../node.zig");

pub const Invalid = error{InvalidTree};

/// Check pre-order layout, link consistency, and that every range lies inside
/// `src`. O(n · depth) — meant for tests and fuzzing.
pub fn validate(src: []const u8, nodes: []const node.Node) Invalid!void {
    if (nodes.len == 0 or nodes[0].kind != .document or nodes[0].parent != node.none) return error.InvalidTree;
    for (nodes, 0..) |n, i| {
        if (@as(u64, n.off) + n.len > src.len) return error.InvalidTree;
        if (@as(u64, n.outer_off) + n.outer_len > src.len) return error.InvalidTree;
        if (n.kind != .list and n.aux_len > 0 and @as(u64, n.aux_off) + n.aux_len > src.len) return error.InvalidTree;
        if (i > 0) {
            if (n.parent >= i) return error.InvalidTree;
            // The previous node is the parent or one of its descendants.
            var a: u32 = @intCast(i - 1);
            while (a != n.parent) {
                if (a == node.none or a < n.parent) return error.InvalidTree;
                a = nodes[a].parent;
            }
        }
        if (n.next != node.none) {
            if (n.next <= i or n.next >= nodes.len or nodes[n.next].parent != n.parent) return error.InvalidTree;
        }
    }
}
