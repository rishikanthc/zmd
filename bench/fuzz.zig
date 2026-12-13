//! Randomized robustness test. Generates markdown-shaped token soup and
//! mutates real documents, then parses (random options), validates the tree,
//! and renders HTML. Build ReleaseSafe so bounds/overflow checks stay on.
//!
//!   zig build fuzz && zig-out/bin/zmd-fuzz SECONDS [SEED] [CORPUS.md...]
//!
//! On a failure the input is written to fuzz-crash-SEED.md.

const std = @import("std");
const zmd = @import("zmd");

pub const tokens = [_][]const u8{
    "*",     "**",    "_",      "__",         "~",      "~~",    "`",            "``",             "[",      "]",                  "(",      ")",         "!",           "<",       ">",
    "&",     "#",     "## ",    "-",          "- ",     "+ ",    "1. ",          "2) ",            " ",      "  ",                 "\t",     "\n",        "\n\n",        "|",       "| a |",
    ":",     "$",     "$$",     "\\",         "a",      "word",  "http://",      "https://x.io/p", "www.",   "@",                  "a@b.co", "<!--",      "-->",         "<a b=\"", "\"",
    "'",     "[^",    "[^1]: ", "[[",         "]]",     "> ",    ">",            "- [ ] ",         "- [x] ", "```",                "~~~",    "    ",      "\\[",         "\\(",     "\\)",
    "\\]",   "&amp;", "&#x",    ";",
    "é",
    "📝",
    "\r\n",  "\r",    "\x00",   "---\n",      "===",    "|---|", "[a]: /u",      "<div>",          "</div>", "<?",                 "?>",     "<![CDATA[", "]]>",         "[x](",    "](y)",
    "![",    "{",     "}",      "<http://a>", "&copy;", "0.",    "9999999999. ", ":::",            "::: d",  "::: figure {#f .w}", ": ",     "{.a}",      "{#i .c k=v}", "{}",      " {-}",
    "]{.s}", "[@",    "[@id]",  "\nTerm\n: ",
};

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
    var nodes: std.ArrayList(zmd.Node) = .empty;
    var html: std.ArrayList(u8) = .empty;
    var buf: std.ArrayList(u8) = .empty;

    const start = std.Io.Clock.now(.awake, io).nanoseconds;
    const deadline = start + seconds * std.time.ns_per_s;
    var iters: usize = 0;
    var bytes: usize = 0;
    var max_ns: i96 = 0;
    while (std.Io.Clock.now(.awake, io).nanoseconds < deadline) : (iters += 1) {
        buf.clearRetainingCapacity();
        if (corpus.items.len > 0 and r.boolean()) {
            // Mutate a slice of a real document.
            const doc = corpus.items[r.uintLessThan(usize, corpus.items.len)];
            const s = r.uintLessThan(usize, doc.len);
            const len = @min(doc.len - s, r.uintLessThan(usize, 8192));
            try buf.appendSlice(gpa, doc[s..][0..len]);
            for (0..r.uintLessThan(usize, 16)) |_| {
                if (buf.items.len == 0) break;
                const at = r.uintLessThan(usize, buf.items.len);
                switch (r.uintLessThan(u8, 3)) {
                    0 => buf.items[at] = r.int(u8),
                    1 => try buf.insertSlice(gpa, at, tokens[r.uintLessThan(usize, tokens.len)]),
                    else => _ = buf.orderedRemove(at),
                }
            }
        } else {
            const n = r.uintLessThan(usize, if (r.uintLessThan(u8, 10) == 0) 20000 else 400);
            for (0..n) |_| try buf.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]);
        }
        const opts: zmd.Options = @bitCast(r.int(u32) & 0x1FFF);
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        parser.parse(buf.items, opts, &nodes) catch |e| return fail(io, seed, buf.items, @errorName(e));
        zmd.validate(buf.items, nodes.items) catch return fail(io, seed, buf.items, "invalid tree");
        html.clearRetainingCapacity();
        zmd.html.render(gpa, &html, buf.items, nodes.items) catch |e| return fail(io, seed, buf.items, @errorName(e));
        var dt = std.Io.Clock.now(.awake, io).nanoseconds - t0;
        // Linear-time guard: anything slower than ~1 µs/byte + 1 ms is
        // re-timed (scheduler noise) and fails only if it stays slow.
        const budget = 1_000_000 + @as(i96, @intCast(buf.items.len)) * 1000;
        var retry: usize = 0;
        while (dt > budget and retry < 3) : (retry += 1) {
            const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
            parser.parse(buf.items, opts, &nodes) catch |e| return fail(io, seed, buf.items, @errorName(e));
            dt = @min(dt, std.Io.Clock.now(.awake, io).nanoseconds - t1);
        }
        if (dt > budget) return fail(io, seed, buf.items, "too slow");
        max_ns = @max(max_ns, dt);
        bytes += buf.items.len;
    }
    var out: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&out, "fuzz ok: {d} inputs, {d:.1} MB, seed {d}, slowest {d} us\n", .{ iters, @as(f64, @floatFromInt(bytes)) / 1e6, seed, @divTrunc(max_ns, 1000) });
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

fn fail(io: std.Io, seed: u64, input: []const u8, why: []const u8) !void {
    var name: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&name, "fuzz-crash-{d}.md", .{seed}) catch "fuzz-crash.md";
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = input }) catch {};
    std.debug.print("FAIL: {s} ({d} bytes) -> {s}\n", .{ why, input.len, path });
    return error.FuzzFailure;
}
