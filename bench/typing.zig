//! Typing benchmark: what a keystroke costs. At random places in each
//! document it types a word a key at a time and backspaces it again, and
//! times each keystroke two ways:
//!   full         re-parse the whole text (what an edit cost before
//!                incremental re-parsing)
//!   incremental  `Document.edit`
//! Each document is measured at three sizes (its first 20 KB, a note; 200
//! KB; the whole file), all with the all-extensions preset.
//!
//!   zig build bench-typing && zig-out/bin/zmd-typing bench/corpus/*.md

const std = @import("std");
const zmd = @import("zmd");

const alloc = std.heap.c_allocator;
const spots = 300;
const word = "hello";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{s:<14} {s:>7}  {s:>10} {s:>10}  {s:>10} {s:>10}  {s:>7} {s:>9}\n", .{ "corpus", "size", "full p50", "full p99", "incr p50", "incr p99", "partial", "re-parsed" });
    for (args[1..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
        const name = std.fs.path.stem(path);
        for ([_]usize{ 20 << 10, 200 << 10, text.len }) |size| {
            if (size != text.len and size * 10 > text.len * 9) continue; // the whole file is next
            const r = try run(io, cut(text, size));
            try out.print(alloc, "{s:<14} {d:>6}K  {d:>8.1}us {d:>8.1}us  {d:>8.1}us {d:>8.1}us  {d:>6.0}% {d:>8.2}%\n", .{
                name,            cut(text, size).len >> 10,
                r.full_p50,      r.full_p99,
                r.incr_p50,      r.incr_p99,
                r.partial * 100, r.reparsed * 100,
            });
            if (size == text.len) break;
        }
    }
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

/// The first `size` bytes, ending at a line end.
fn cut(text: []const u8, size: usize) []const u8 {
    if (size >= text.len) return text;
    const nl = std.mem.lastIndexOfScalar(u8, text[0..size], '\n') orelse return text[0..size];
    return text[0 .. nl + 1];
}

const Result = struct { full_p50: f64, full_p99: f64, incr_p50: f64, incr_p99: f64, partial: f64, reparsed: f64 };

fn run(io: std.Io, text: []const u8) !Result {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    // Places to type: just before a random line end, as when writing.
    var at: [spots]usize = undefined;
    for (&at) |*a| {
        const s = r.uintLessThan(usize, text.len);
        a.* = std.mem.indexOfScalarPos(u8, text, s, '\n') orelse text.len;
    }

    var full_ns: std.ArrayList(u64) = .empty;
    defer full_ns.deinit(alloc);
    var incr_ns: std.ArrayList(u64) = .empty;
    defer incr_ns.deinit(alloc);

    // full: splice into a buffer, parse it all
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, text);
    var parser = zmd.Parser.init(alloc);
    defer parser.deinit();
    var nodes: std.ArrayList(zmd.Node) = .empty;
    defer nodes.deinit(alloc);
    try parser.parse(buf.items, .all, &nodes); // warm
    for (at) |a| {
        for (0..word.len * 2) |k| {
            const t0 = now(io);
            if (k < word.len) try buf.insert(alloc, a + k, word[k]) else _ = buf.orderedRemove(a + word.len * 2 - k - 1);
            try parser.parse(buf.items, .all, &nodes);
            try full_ns.append(alloc, now(io) - t0);
        }
    }

    // incremental
    const d = try zmd.Document.create(alloc, text, .all);
    defer d.destroy();
    d.verify = false;
    var partial: usize = 0;
    var reparsed: f64 = 0;
    for (at) |a| {
        for (0..word.len * 2) |k| {
            const t0 = now(io);
            const c = if (k < word.len) try d.edit(a + k, 0, word[k .. k + 1]) else try d.edit(a + word.len * 2 - k - 1, 1, "");
            try incr_ns.append(alloc, now(io) - t0);
            if (c.full == 0) partial += 1;
            reparsed += @as(f64, @floatFromInt(c.new_byte_end - c.byte_start)) / @as(f64, @floatFromInt(d.src.items.len));
        }
    }
    const n: f64 = @floatFromInt(incr_ns.items.len);
    return .{
        .full_p50 = pct(full_ns.items, 50),
        .full_p99 = pct(full_ns.items, 99),
        .incr_p50 = pct(incr_ns.items, 50),
        .incr_p99 = pct(incr_ns.items, 99),
        .partial = @as(f64, @floatFromInt(partial)) / n,
        .reparsed = reparsed / n,
    };
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.now(.awake, io).nanoseconds);
}

/// The `p`th percentile, in microseconds.
fn pct(xs: []u64, p: usize) f64 {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    const i = @min(xs.len - 1, xs.len * p / 100);
    return @as(f64, @floatFromInt(xs[i])) / 1000;
}
