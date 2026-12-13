//! Appends nodes in pre-order, maintaining parent/next links with an explicit
//! stack (no recursion, so nesting depth costs heap, never call stack).

const std = @import("std");
const node = @import("../node.zig");

const Node = node.Node;
const none = node.none;

pub const Builder = struct {
    gpa: std.mem.Allocator,
    nodes: *std.ArrayList(Node),
    stack: std.ArrayList(Frame) = .empty,

    pub const Frame = struct { node: u32, last: u32 = none, block: u32 = none };

    pub fn deinit(b: *Builder) void {
        b.stack.deinit(b.gpa);
    }

    pub fn top(b: *Builder) *Frame {
        return &b.stack.items[b.stack.items.len - 1];
    }

    /// Append `n` as the last child of the node on top of the stack.
    pub fn add(b: *Builder, n_in: Node) !u32 {
        var n = n_in;
        // Reserve first, so a failed append can't leave `next` pointing past the end.
        try b.nodes.ensureUnusedCapacity(b.gpa, 1);
        const idx: u32 = @intCast(b.nodes.items.len);
        if (b.stack.items.len > 0) {
            const t = b.top();
            n.parent = t.node;
            if (t.last != none) b.nodes.items[t.last].next = idx;
            t.last = idx;
        }
        b.nodes.appendAssumeCapacity(n);
        return idx;
    }

    pub fn push(b: *Builder, idx: u32, block: u32) !void {
        try b.stack.append(b.gpa, .{ .node = idx, .block = block });
    }

    pub fn pop(b: *Builder) u32 {
        return b.stack.pop().?.node;
    }

    pub fn text(b: *Builder, s: usize, e: usize, flags: u16) !void {
        _ = try b.add(.{ .kind = .text, .flags = flags, .off = @intCast(s), .len = @intCast(e - s), .outer_off = @intCast(s), .outer_len = @intCast(e - s) });
    }
};
