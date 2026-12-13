//! A small ZIP writer for the container formats (EPUB, DOCX): files in the
//! order added, each deflated (std's compressor) unless that doesn't make it
//! smaller or it's marked `store` (an EPUB's `mimetype` must be first and
//! stored). No I/O and no clock: the archive is built in memory and every
//! entry carries the same fixed timestamp, so an export is reproducible and
//! runs in wasm.
//!
//!   var z: zip.Writer = .{ .a = arena };
//!   try z.add("mimetype", "application/epub+zip", .{ .store = true });
//!   try z.add("OEBPS/a.xhtml", xhtml, .{});
//!   const bytes = try z.finish();

const std = @import("std");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;

pub const AddOptions = struct { store: bool = false };

const Entry = struct { name: []const u8, crc: u32, size: u32, csize: u32, method: u16, offset: u32 };

// 1980-01-01 00:00, the earliest DOS date: a fixed, reproducible stamp
const dos_time: u16 = 0;
const dos_date: u16 = (0 << 9) | (1 << 5) | 1;

pub const Writer = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    pub fn add(z: *Writer, name: []const u8, data: []const u8, opts: AddOptions) !void {
        const crc = std.hash.Crc32.hash(data);
        var body = data;
        var method: u16 = 0;
        if (!opts.store and data.len > 64) {
            const packed_ = try deflate(z.a, data);
            if (packed_.len < data.len) {
                body = packed_;
                method = 8;
            }
        }
        const offset: u32 = @intCast(z.buf.items.len);
        try z.u32le(0x04034b50);
        try z.u16le(20); // version needed
        try z.u16le(0x0800); // flags: names are UTF-8
        try z.u16le(method);
        try z.u16le(dos_time);
        try z.u16le(dos_date);
        try z.u32le(crc);
        try z.u32le(@intCast(body.len));
        try z.u32le(@intCast(data.len));
        try z.u16le(@intCast(name.len));
        try z.u16le(0); // extra
        try z.buf.appendSlice(z.a, name);
        try z.buf.appendSlice(z.a, body);
        try z.entries.append(z.a, .{ .name = name, .crc = crc, .size = @intCast(data.len), .csize = @intCast(body.len), .method = method, .offset = offset });
    }

    /// The central directory and end record; the archive's bytes.
    pub fn finish(z: *Writer) ![]const u8 {
        const dir_at: u32 = @intCast(z.buf.items.len);
        for (z.entries.items) |e| {
            try z.u32le(0x02014b50);
            try z.u16le(20); // made by
            try z.u16le(20); // needed
            try z.u16le(0x0800);
            try z.u16le(e.method);
            try z.u16le(dos_time);
            try z.u16le(dos_date);
            try z.u32le(e.crc);
            try z.u32le(e.csize);
            try z.u32le(e.size);
            try z.u16le(@intCast(e.name.len));
            try z.u16le(0); // extra
            try z.u16le(0); // comment
            try z.u16le(0); // disk
            try z.u16le(0); // internal attributes
            try z.u32le(0); // external attributes
            try z.u32le(e.offset);
            try z.buf.appendSlice(z.a, e.name);
        }
        const dir_len: u32 = @as(u32, @intCast(z.buf.items.len)) - dir_at;
        try z.u32le(0x06054b50);
        try z.u16le(0);
        try z.u16le(0);
        try z.u16le(@intCast(z.entries.items.len));
        try z.u16le(@intCast(z.entries.items.len));
        try z.u32le(dir_len);
        try z.u32le(dir_at);
        try z.u16le(0);
        return z.buf.items;
    }

    fn u16le(z: *Writer, v: u16) !void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try z.buf.appendSlice(z.a, &b);
    }

    fn u32le(z: *Writer, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try z.buf.appendSlice(z.a, &b);
    }
};

/// Raw deflate (no zlib or gzip framing), as ZIP stores it.
pub fn deflate(a: Allocator, data: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(a, data.len / 2 + 64);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    // the compressor's tables are large: on the heap, not the (wasm) stack
    const c = try a.create(flate.Compress);
    defer a.destroy(c);
    c.* = try flate.Compress.init(&out.writer, window, .raw, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return out.written();
}

test "zip: stored and deflated entries round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var z: Writer = .{ .a = a };
    var lb: std.ArrayList(u8) = .empty;
    for (0..40) |_| try lb.appendSlice(a, "the quick brown fox jumps over the lazy dog. ");
    const long = lb.items;
    try z.add("mimetype", "application/epub+zip", .{ .store = true });
    try z.add("dir/long.txt", long, .{});
    const bytes = try z.finish();
    // mimetype first, stored, at offset 30 as EPUB readers expect
    try std.testing.expectEqualStrings("mimetype", bytes[30..38]);
    try std.testing.expectEqualStrings("application/epub+zip", bytes[38..58]);
    const end = bytes[bytes.len - 22 ..];
    try std.testing.expectEqual(@as(u32, 0x06054b50), std.mem.readInt(u32, end[0..4], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, end[10..12], .little));
    // the deflated entry inflates back to the original
    const e = z.entries.items[1];
    try std.testing.expect(e.method == 8 and e.csize < e.size);
    const at = e.offset + 30 + e.name.len;
    var in: std.Io.Reader = .fixed(bytes[at .. at + e.csize]);
    var dbuf: [flate.max_window_len]u8 = undefined;
    var d: flate.Decompress = .init(&in, .raw, &dbuf);
    var got: std.Io.Writer.Allocating = .init(a);
    _ = try d.reader.streamRemaining(&got.writer);
    try std.testing.expectEqualStrings(long, got.written());
}
