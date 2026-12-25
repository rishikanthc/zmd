//! Edit fuzzer: random documents, then runs of random edits on a live
//! `Document`. After every edit the node array must equal a full parse of
//! the edited text, and the change it reported must hold
//! (`zmd.incremental.check`). Edits mimic an editor: typing at one place,
//! deleting a span, pasting a token, editing at a line start; plus some
//! that no editor makes (random bytes, splitting UTF-8 or `\r\n`).
//!
//!   zig build fuzz-edit && zig-out/bin/zmd-fuzz-edit SECONDS [SEED] [CORPUS.md...]
//!
//! On a failure the text before the failing edit is written to
//! fuzz-edit-SEED.md and the inserted bytes to fuzz-edit-SEED.ins; the
//! offset, deleted length and options are printed.

const std = @import("std");
const zmd = @import("zmd");
const tokens = @import("fuzz.zig").tokens;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds: i96 = if (args.len > 1) try std.fmt.parseInt(i96, args[1], 10) else 10;
    const seed: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1;

    var corpus: std.ArrayList([]u8) = .empty;
    for (if (args.len > 3) args[3..] else &.{}) |p| {
        try corpus.append(gpa, try std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .unlimited));
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var parser = zmd.Parser.init(gpa);
    var fresh: std.ArrayList(zmd.Node) = .empty;
    var old: std.ArrayList(zmd.Node) = .empty;
    var before: std.ArrayList(u8) = .empty;
    var buf: std.ArrayList(u8) = .empty;
    var ins: std.ArrayList(u8) = .empty;

    const start = std.Io.Clock.now(.awake, io).nanoseconds;
    const deadline = start + seconds * std.time.ns_per_s;
    var docs: usize = 0;
    var edits: usize = 0;
    var full: usize = 0;
    var reparsed: u64 = 0;
    var total: u64 = 0;
    while (std.Io.Clock.now(.awake, io).nanoseconds < deadline) : (docs += 1) {
        buf.clearRetainingCapacity();
        const shape = r.uintLessThan(u8, 3);
        if (shape == 0) {
            try structured(gpa, r, &buf);
        } else if (corpus.items.len > 0 and shape == 1) {
            const doc = corpus.items[r.uintLessThan(usize, corpus.items.len)];
            const s = r.uintLessThan(usize, doc.len);
            try buf.appendSlice(gpa, doc[s..][0..@min(doc.len - s, r.uintLessThan(usize, 8192))]);
        } else {
            for (0..r.uintLessThan(usize, 400)) |_| try buf.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]);
        }
        const opts: zmd.Options = switch (r.uintLessThan(u8, 4)) {
            0 => @bitCast(r.int(u32) & 0x1FFF),
            1 => .all,
            2 => .gfm,
            else => .commonmark,
        };
        const d = try zmd.Document.create(gpa, buf.items, opts);
        defer d.destroy();

        var cursor: usize = 0;
        for (0..1 + r.uintLessThan(usize, 100)) |_| {
            const len = d.src.items.len;
            // where
            var off = switch (r.uintLessThan(u8, 4)) {
                0, 1 => @min(cursor, len), // keep typing where the last edit was
                2 => lineStart(d.src.items, r.uintAtMost(usize, len)),
                else => r.uintAtMost(usize, len),
            };
            off = @min(off, len);
            // how much goes
            const room = len - off;
            const del = switch (r.uintLessThan(u8, 20)) {
                0...9 => 0,
                10...16 => @min(room, 1 + r.uintLessThan(usize, 8)),
                17, 18 => @min(room, r.uintLessThan(usize, 65)),
                else => r.uintAtMost(usize, room),
            };
            // what comes in
            ins.clearRetainingCapacity();
            switch (r.uintLessThan(u8, 10)) {
                0...2 => if (del == 0) try ins.append(gpa, 'a'),
                3...4 => try ins.append(gpa, " \na*-#>|`$:[]{}\t"[r.uintLessThan(usize, 16)]),
                5 => try ins.appendSlice(gpa, ([_][]const u8{ "\n- ", "\n\n", "\n  - ", "\n> ", "\n:::\n", "\n1. ", "- ", "> " })[r.uintLessThan(usize, 8)]),
                6...8 => for (0..1 + r.uintLessThan(usize, 3)) |_| try ins.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]),
                else => try ins.append(gpa, r.int(u8)),
            }

            before.clearRetainingCapacity();
            try before.appendSlice(gpa, d.src.items);
            old.clearRetainingCapacity();
            try old.appendSlice(gpa, d.nodes.items);

            const change = d.edit(off, del, ins.items) catch |e| return fail(io, seed, before.items, off, del, ins.items, opts, @errorName(e));
            try parser.parse(d.src.items, opts, &fresh);
            zmd.validate(d.src.items, d.nodes.items) catch return fail(io, seed, before.items, off, del, ins.items, opts, "invalid tree");
            const edit: zmd.incremental.Edit = .{ .off = @intCast(off), .del = @intCast(del), .ins = @intCast(ins.items.len) };
            if (zmd.incremental.check(old.items, before.items.len, d.nodes.items, d.src.items.len, fresh.items, edit, change)) |m|
                return fail(io, seed, before.items, off, del, ins.items, opts, m.what);
            if (try stateDrift(gpa, d)) |why| return fail(io, seed, before.items, off, del, ins.items, opts, why);

            cursor = off + ins.items.len;
            edits += 1;
            if (change.full != 0) full += 1;
            reparsed += change.new_byte_end - change.byte_start;
            total += d.src.items.len;
        }
    }
    var out: [256]u8 = undefined;
    const pct = if (total == 0) 0 else @as(f64, @floatFromInt(reparsed)) * 100 / @as(f64, @floatFromInt(total));
    const msg = try std.fmt.bufPrint(&out, "fuzz-edit ok: {d} documents, {d} edits ({d} full), re-parsed {d:.1}% of the text, seed {d}\n", .{ docs, edits, full, pct, seed });
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

/// The document's own state (sync points, definitions) must be what a full
/// parse would give it.
fn stateDrift(gpa: std.mem.Allocator, d: *const zmd.Document) !?[]const u8 {
    const f = try zmd.Document.create(gpa, d.src.items, d.opts);
    defer f.destroy();
    if (f.syncs.items.len != d.syncs.items.len) return "sync points drifted (count)";
    for (f.syncs.items, d.syncs.items) |a, b| if (!std.meta.eql(a, b)) return "sync points drifted";
    const a = &d.parser.refs.map;
    const b = &f.parser.refs.map;
    if (a.count() != b.count()) return "definitions drifted (count)";
    var it = b.iterator();
    while (it.next()) |e| {
        const v = a.get(e.key_ptr.*) orelse return "definitions drifted (label)";
        if (!std.meta.eql(v, e.value_ptr.*)) return "definitions drifted (range)";
    }
    return null;
}

/// A document of lines in the shapes Z6 resumes inside: long lists (nested,
/// ordered, loose), quotes and callouts, `:::` divs, footnotes, with
/// paragraphs, headings, fences and blanks between.
fn structured(gpa: std.mem.Allocator, r: std.Random, buf: *std.ArrayList(u8)) !void {
    const lines = [_][]const u8{
        "- item",         "- item with **bold** and `code`", "  - nested",        "    - deeper", "* other marker",  "+ plus",
        "1. one",         "2. two",                          "10) paren",         "- [ ] task",   "- [x] done",      "  continuation",
        "lazy line",      "",                                "",                  "",             "> quote",         "> > nested quote",
        ">",              "> [!NOTE] title",                 "> - list in quote", "::: note",     "::: figure {#f}", ":::",
        "[^1]: footnote", "    indented in note",            "# Heading",         "## Sub {#s}",  "para text",       "```",
        "~~~",            "$$",                              "| a | b |",         "|---|---|",    "---",             "Term",
        ": def",          "{.cls}",                          "<div>",             "</div>",       "[x]: /url",       "see [x] and [y]",
        "\t- tabbed",
    };
    // frontmatter, half the time (edits re-parse just it)
    if (r.boolean()) {
        const keys = [_][]const u8{ "title: A note", "tags: [a, b]", "", "  - item", "date: 2024-01-01", "---x", "...", "# not a heading" };
        try buf.appendSlice(gpa, "---\n");
        for (0..r.uintLessThan(usize, 8)) |_| {
            try buf.appendSlice(gpa, keys[r.uintLessThan(usize, keys.len)]);
            try buf.append(gpa, '\n');
        }
        try buf.appendSlice(gpa, "---\n");
    }
    for (0..r.uintLessThan(usize, 300)) |_| {
        try buf.appendSlice(gpa, lines[r.uintLessThan(usize, lines.len)]);
        try buf.append(gpa, '\n');
    }
}

fn lineStart(src: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and src[i - 1] != '\n') i -= 1;
    return i;
}

fn fail(io: std.Io, seed: u64, text: []const u8, off: usize, del: usize, ins: []const u8, opts: zmd.Options, why: []const u8) !void {
    var name: [64]u8 = undefined;
    const md = std.fmt.bufPrint(&name, "fuzz-edit-{d}.md", .{seed}) catch "fuzz-edit.md";
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = md, .data = text }) catch {};
    var name2: [64]u8 = undefined;
    const insp = std.fmt.bufPrint(&name2, "fuzz-edit-{d}.ins", .{seed}) catch "fuzz-edit.ins";
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = insp, .data = ins }) catch {};
    std.debug.print("FAIL: {s}: edit off={d} del={d} ins={d} bytes, options=0x{x} ({d}-byte text) -> {s}, {s}\n", .{ why, off, del, ins.len, @as(u32, @bitCast(opts)), text.len, md, insp });
    return error.FuzzFailure;
}
