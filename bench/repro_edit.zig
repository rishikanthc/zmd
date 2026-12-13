//! Replay one edit-fuzzer failure and show where the incremental parse
//! departs from a full one.
//!
//!   zig build fuzz-edit && zig-out/bin/zmd-repro-edit fuzz-edit-SEED.md fuzz-edit-SEED.ins OFF DEL OPTIONS_HEX

const std = @import("std");
const zmd = @import("zmd");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 6) return error.Usage;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .unlimited);
    const ins = try std.Io.Dir.cwd().readFileAlloc(io, args[2], gpa, .unlimited);
    const off = try std.fmt.parseInt(usize, args[3], 10);
    const del = try std.fmt.parseInt(usize, args[4], 10);
    const opts: zmd.Options = @bitCast(try std.fmt.parseInt(u32, args[5], 16));

    const d = try zmd.Document.create(gpa, text, opts);
    d.verify = false;
    std.debug.print("sync points before: {d}\n", .{d.syncs.items.len});
    const old = try gpa.dupe(zmd.Node, d.nodes.items);
    const old_len = d.src.items.len;
    const c = try d.edit(off, del, ins);
    std.debug.print("change: {any}\n", .{c});
    var p = zmd.Parser.init(gpa);
    var fresh: std.ArrayList(zmd.Node) = .empty;
    try p.parse(d.src.items, opts, &fresh);
    const f = try zmd.Document.create(gpa, d.src.items, opts);
    for (f.syncs.items, 0..) |x, i| {
        const y: ?@TypeOf(x) = if (i < d.syncs.items.len) d.syncs.items[i] else null;
        if (y == null or !std.meta.eql(x, y.?)) std.debug.print("sync {d}: full {any}\n         incr {any}\n", .{ i, x, y });
    }
    std.debug.print("nodes: incremental {d}, full {d}\n", .{ d.nodes.items.len, fresh.items.len });
    const e: zmd.incremental.Edit = .{ .off = @intCast(@min(off, old_len)), .del = @intCast(@min(del, old_len - @min(off, old_len))), .ins = @intCast(ins.len) };
    if (zmd.incremental.check(old, old_len, d.nodes.items, d.src.items.len, fresh.items, e, c)) |m| {
        std.debug.print("check: {s} at {d}\n", .{ m.what, m.index });
        if (m.index != zmd.none and m.index < old.len) std.debug.print("  old {any}\n  new {any}\n", .{ old[m.index], d.nodes.items[m.index] });
        for (old, 0..) |n, i| std.debug.print("  old[{d}] {s} parent={d} next={d} outer={d}+{d}\n", .{ i, @tagName(n.kind), n.parent, n.next, n.outer_off, n.outer_len });
    }
    const n = @min(d.nodes.items.len, fresh.items.len);
    for (0..n) |i| {
        const a = d.nodes.items[i];
        const b = fresh.items[i];
        if (!std.meta.eql(a, b)) {
            std.debug.print("first difference at node {d}\n  incremental {any}\n  full        {any}\n", .{ i, a, b });
            const s = @min(a.outer_off, b.outer_off);
            const lo = s -| 80;
            const hi = @min(d.src.items.len, s + 80);
            std.debug.print("text around {d}:\n---\n{s}\n---\n", .{ s, d.src.items[lo..hi] });
            return;
        }
    }
    std.debug.print("no difference in the first {d} nodes\n", .{n});
}
