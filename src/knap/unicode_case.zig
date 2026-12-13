//! Simple Unicode case mapping (ASCII, Latin-1, Latin Extended-A, Latin Extended
//! Additional, Greek, Cyrillic, Armenian) plus the few multi-character special
//! cases JavaScript applies (ß → SS, İ → i̇, final sigma). Everything outside those
//! ranges maps to itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");

fn inRange(cp: u21, lo: u21, hi: u21) bool {
    return cp >= lo and cp <= hi;
}

/// Pairs where the even code point is upper case and the next one lower case.
fn evenUpperPair(cp: u21) bool {
    return inRange(cp, 0x100, 0x12F) or inRange(cp, 0x132, 0x137) or inRange(cp, 0x14A, 0x177) or
        inRange(cp, 0x1E00, 0x1E95) or inRange(cp, 0x1EA0, 0x1EFF) or
        inRange(cp, 0x3D8, 0x3EF) or inRange(cp, 0x460, 0x481) or inRange(cp, 0x48A, 0x4BF) or
        inRange(cp, 0x4D0, 0x52F) or
        inRange(cp, 0x1DE, 0x1EF) or inRange(cp, 0x1F8, 0x21F) or inRange(cp, 0x222, 0x233) or
        inRange(cp, 0x246, 0x24F);
}

/// Pairs where the odd code point is upper case and the next one lower case.
fn oddUpperPair(cp: u21) bool {
    return inRange(cp, 0x139, 0x148) or inRange(cp, 0x179, 0x17E) or inRange(cp, 0x4C1, 0x4CE) or
        inRange(cp, 0x1CD, 0x1DC);
}

/// Digraph letters: upper (U+01C4), title (U+01C5), lower (U+01C6) and the like.
fn digraphBase(cp: u21) ?u21 {
    return switch (cp) {
        0x1C4...0x1CC => 0x1C4 + (cp - 0x1C4) / 3 * 3,
        0x1F1...0x1F3 => 0x1F1,
        else => null,
    };
}

pub fn toUpperCp(cp: u21) u21 {
    if (cp < 0x80) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    if (cp < 0x100) {
        if (cp == 0xB5) return 0x39C;
        if (cp == 0xFF) return 0x178;
        if (cp >= 0xE0 and cp != 0xF7) return cp - 32;
        return cp;
    }
    if (cp == 0x131) return 'I';
    if (cp == 0x17F) return 'S';
    if (digraphBase(cp)) |b| return b;
    if (evenUpperPair(cp)) return if (cp & 1 == 1) cp - 1 else cp;
    if (oddUpperPair(cp)) return if (cp & 1 == 0) cp - 1 else cp;
    // Greek
    if (cp == 0x3C2) return 0x3A3;
    if (inRange(cp, 0x3B1, 0x3CB)) return cp - 32;
    switch (cp) {
        0x3AC => return 0x386,
        0x3AD...0x3AF => return cp - 0x25,
        0x3CC => return 0x38C,
        0x3CD, 0x3CE => return cp - 0x3F,
        else => {},
    }
    // Cyrillic
    if (inRange(cp, 0x430, 0x44F)) return cp - 32;
    if (inRange(cp, 0x450, 0x45F)) return cp - 80;
    if (cp == 0x4CF) return 0x4C0;
    // Armenian
    if (inRange(cp, 0x561, 0x586)) return cp - 48;
    return cp;
}

pub fn toLowerCp(cp: u21) u21 {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    if (cp < 0x100) {
        if (cp >= 0xC0 and cp <= 0xDE and cp != 0xD7) return cp + 32;
        return cp;
    }
    if (cp == 0x178) return 0xFF;
    if (digraphBase(cp)) |b| return b + 2;
    if (cp == 0x130) return 'i'; // callers handle the combining dot
    if (evenUpperPair(cp)) return if (cp & 1 == 0) cp + 1 else cp;
    if (oddUpperPair(cp)) return if (cp & 1 == 1) cp + 1 else cp;
    // Greek
    if (inRange(cp, 0x391, 0x3AB) and cp != 0x3A2) return cp + 32;
    switch (cp) {
        0x386 => return 0x3AC,
        0x388...0x38A => return cp + 0x25,
        0x38C => return 0x3CC,
        0x38E, 0x38F => return cp + 0x3F,
        else => {},
    }
    // Cyrillic
    if (inRange(cp, 0x410, 0x42F)) return cp + 32;
    if (inRange(cp, 0x400, 0x40F)) return cp + 80;
    if (cp == 0x4C0) return 0x4CF;
    // Armenian
    if (inRange(cp, 0x531, 0x556)) return cp + 48;
    return cp;
}

/// A letter this module knows has case.
pub fn isCased(cp: u21) bool {
    return toUpperCp(cp) != cp or toLowerCp(cp) != cp or specialUpper(cp) != null;
}

/// Multi-character upper case mappings (SpecialCasing.txt, unconditional ones).
fn specialUpper(cp: u21) ?[]const u8 {
    return switch (cp) {
        0xDF => "SS",
        0x149 => "\u{2BC}N",
        0x1F0 => "J\u{30C}",
        0x390 => "\u{399}\u{308}\u{301}",
        0x3B0 => "\u{3A5}\u{308}\u{301}",
        0x587 => "\u{535}\u{552}",
        0xFB00 => "FF",
        0xFB01 => "FI",
        0xFB02 => "FL",
        0xFB03 => "FFI",
        0xFB04 => "FFL",
        0xFB05, 0xFB06 => "ST",
        else => null,
    };
}

/// Append the upper case form of `cp` (ß becomes "SS").
pub fn appendUpper(arena: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    if (specialUpper(cp)) |sp| return out.appendSlice(arena, sp);
    try js.appendCodePoint(arena, out, toUpperCp(cp));
}

/// `String.prototype.toUpperCase`.
pub fn upper(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        if (d.cp < 0x80) {
            out.appendAssumeCapacity(std.ascii.toUpper(@intCast(d.cp)));
        } else if (d.len == 1) {
            out.appendAssumeCapacity(s[i]);
        } else try appendUpper(arena, &out, d.cp);
        i += d.len;
    }
    return out.items;
}

/// `String.prototype.toLowerCase` (including İ and the final-sigma rule).
pub fn lower(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var i: usize = 0;
    var prev_cased = false;
    while (i < s.len) {
        const d = js.decodeAt(s, i);
        const cp = d.cp;
        if (cp < 0x80) {
            out.appendAssumeCapacity(std.ascii.toLower(@intCast(cp)));
            prev_cased = std.ascii.isAlphabetic(@intCast(cp));
        } else if (d.len == 1) {
            out.appendAssumeCapacity(s[i]);
            prev_cased = false;
        } else if (cp == 0x130) {
            try out.appendSlice(arena, "i\u{307}");
            prev_cased = true;
        } else if (cp == 0x3A3) {
            // Final sigma: preceded by a cased letter and not followed by one.
            var followed = false;
            const j = i + d.len;
            if (j < s.len) {
                const n = js.decodeAt(s, j);
                followed = isCased(n.cp);
            }
            try js.appendCodePoint(arena, &out, if (prev_cased and !followed) 0x3C2 else 0x3C3);
            prev_cased = true;
        } else {
            const l = toLowerCp(cp);
            try js.appendCodePoint(arena, &out, l);
            prev_cased = isCased(cp);
        }
        i += d.len;
    }
    return out.items;
}

test "case mapping" {
    const t = std.testing;
    var as = std.heap.ArenaAllocator.init(t.allocator);
    defer as.deinit();
    const a = as.allocator();
    try t.expectEqualStrings("HÉLLO ÀÖ Ž ΑΒΓ ПРИВЕТ ЁЖ", try upper(a, "héllo àö ž αβγ привет ёж"));
    try t.expectEqualStrings("héllo àö ž αβγ привет ёж", try lower(a, "HÉLLO ÀÖ Ž ΑΒΓ ПРИВЕТ ЁЖ"));
    try t.expectEqualStrings("STRASSE", try upper(a, "straße"));
    try t.expectEqualStrings("οδυσσεύς", try lower(a, "ΟΔΥΣΣΕΎΣ"));
    try t.expectEqualStrings("日本 ok", try lower(a, "日本 OK"));
}
