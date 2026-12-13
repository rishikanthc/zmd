//! The output model: one flat, pre-order array of fixed-size nodes.
//!
//! Pre-order means a node's descendants immediately follow it, so a subtree is
//! the contiguous slice `[i, end)`, the first child (if any) is `i + 1`, and a
//! full traversal is a plain loop over the array. Links are u32 indices with
//! `none` (0xFFFF_FFFF) for "no node". Nothing points into Zig memory, so the
//! array can be handed to Swift/C as-is.
//!
//! Every node carries two UTF-8 byte ranges into the source:
//!   content (`off`/`len`)        the node's text: heading text, link label,
//!                                 code without fences, emphasis without `*`
//!   outer   (`outer_off/len`)    the full extent, markers included: `## Hi`,
//!                                 `**bold**`, `[label](url)`, the whole fence
//! The difference between the two is exactly the markup an editor dims.

const std = @import("std");

pub const none: u32 = std.math.maxInt(u32);

/// Node kinds. Values are ABI (mirrored in include/zmd.h) — append only.
pub const Kind = enum(u16) {
    // ---- blocks ----
    document = 0,
    paragraph = 1,
    /// flags = level 1..6 (bit 3 set when written setext-style).
    heading = 2,
    /// flags = Callout (0 = plain quote); aux = callout title.
    block_quote = 3,
    /// flags = list_* bits; aux_off = start number (ordered); aux_len = marker byte.
    list = 4,
    /// flags = item_* bits; aux = the `[ ]` task box when item_task is set.
    list_item = 5,
    /// flags = code_fenced | code_indented; aux = info string.
    /// Children: one `text` per line (text.flags = leading spaces to prepend).
    code_block = 6,
    thematic_break = 7,
    /// flags = column count. Children: table_row.
    table = 8,
    /// flags = row_header for the header row. Children: table_cell.
    table_row = 9,
    /// flags = Align.
    table_cell = 10,
    /// `$$ … $$` / `\[ … \]`. flags = math_* bits. Children: one `text` per line.
    math_block = 11,
    /// Leading `---` YAML block. Children: one `text` per line.
    frontmatter = 12,
    /// `[^label]: …`. aux = label. Children: blocks.
    footnote_def = 13,
    /// `[label]: dest "title"`. content = label; aux = destination.
    link_def = 14,
    /// Raw HTML block. flags = start condition (1–7). Children: one `text` per line.
    html_block = 15,
    /// `::: name {attrs}` … `:::` fenced container. aux = the info string
    /// after the colons (name and attributes). Children: blocks.
    div = 16,
    /// A line holding only `{attrs}`; applies to the next block. content =
    /// the attribute block, braces included.
    attributes = 17,
    /// `: text` after a blank line: the caption of the preceding block.
    /// content = the text after `: `; aux = trailing `{attrs}`, if any.
    caption = 18,
    /// Definition list. Children: def_term, def_desc.
    def_list = 19,
    /// One term line. aux = trailing `{attrs}`, if any.
    def_term = 20,
    /// `: definition`. Children: blocks.
    def_desc = 21,

    // ---- inlines ----
    text = 32,
    soft_break = 33,
    hard_break = 34,
    emph = 35,
    strong = 36,
    strikethrough = 37,
    /// Children: `text` pieces, one per source line, joined by a space.
    code_span = 38,
    /// aux = destination. Title (if any) follows it in the source; see `linkTitle`.
    link = 39,
    /// aux = destination; children = alt text.
    image = 40,
    /// `<https://…>` or a bare URL. content = visible text; aux = destination.
    /// flags = autolink_email | autolink_www.
    autolink = 41,
    /// flags = math_* bits. Children: `text` pieces like code_span.
    math_span = 42,
    /// `[[target|label]]`. content = label (or target); aux = target.
    wikilink = 43,
    /// `[^label]`. aux = label.
    footnote_ref = 44,
    /// `&amp;` / `&#123;`. content = the whole reference.
    entity = 45,
    /// Raw inline HTML (tag, comment, …). Children: `text` pieces per line,
    /// joined by a newline.
    html_inline = 46,
    /// `[text]{attrs}` bracketed span. aux = the attribute block, braces
    /// included. Children: inlines.
    span = 47,
    /// `[@id]` cross-reference. content = aux = the id.
    xref = 48,
    _,

    pub fn isBlock(k: Kind) bool {
        return @backingInt(k) < 32;
    }
};

pub const Node = extern struct {
    kind: Kind,
    flags: u16 = 0,
    parent: u32 = none,
    next: u32 = none,
    off: u32,
    len: u32,
    outer_off: u32,
    outer_len: u32,
    aux_off: u32 = 0,
    aux_len: u32 = 0,

    pub fn content(n: Node, src: []const u8) []const u8 {
        return src[n.off..][0..n.len];
    }
    pub fn outer(n: Node, src: []const u8) []const u8 {
        return src[n.outer_off..][0..n.outer_len];
    }
    pub fn aux(n: Node, src: []const u8) []const u8 {
        return src[n.aux_off..][0..n.aux_len];
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 36);
}

// ---- flag values ----

pub const heading_setext: u16 = 1 << 3;

pub const list_ordered: u16 = 1 << 0;
pub const list_tight: u16 = 1 << 1;

pub const item_task: u16 = 1 << 0;
pub const item_checked: u16 = 1 << 1;

pub const code_fenced: u16 = 1 << 0;
pub const code_indented: u16 = 1 << 1;

pub const row_header: u16 = 1 << 0;

/// Body uses LaTeX-only delimiters (`\(…\)`, `\[…\]`), so it cannot be Typst.
pub const math_latex: u16 = 1 << 0;
/// Display style (`$$…$$` / `\[…\]`).
pub const math_display: u16 = 1 << 1;

pub const autolink_email: u16 = 1 << 0;
pub const autolink_www: u16 = 1 << 1;

pub const Align = enum(u16) { none = 0, left = 1, center = 2, right = 3 };

pub const Callout = enum(u16) {
    none = 0,
    note = 1,
    tip = 2,
    important = 3,
    warning = 4,
    caution = 5,

    pub fn fromName(name: []const u8) Callout {
        const names = [_][]const u8{ "NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION" };
        for (names, 1..) |n, i| {
            if (std.ascii.eqlIgnoreCase(name, n)) return @fromBackingInt(@intCast(i));
        }
        return .none;
    }
};

/// Parse options. Bit positions are ABI (ZMD_OPT_* in include/zmd.h).
pub const Options = packed struct(u32) {
    /// GFM pipe tables.
    tables: bool = true,
    /// GFM `~~strike~~`.
    strikethrough: bool = true,
    /// GFM `- [ ]` / `- [x]` task items.
    tasklists: bool = true,
    /// GFM bare `https://…` and `www.…` links.
    autolinks: bool = true,
    /// `$…$`, `$$…$$`, `\(…\)`, `\[…\]` math, inline and display.
    math: bool = false,
    /// `[[target]]` / `[[target|label]]`.
    wikilinks: bool = false,
    /// `> [!NOTE] title` GitHub alerts.
    callouts: bool = false,
    /// Leading `---` YAML frontmatter.
    frontmatter: bool = false,
    /// `[^label]` references and `[^label]: …` definitions.
    footnotes: bool = false,
    /// `{#id .class key=val}` attribute blocks: trailing on headings,
    /// paragraphs, captions, terms, table cells and rows (stored in `aux`,
    /// braces included); alone on a line (an `attributes` node); and
    /// `[text]{…}` spans.
    attributes: bool = false,
    /// `::: name` fenced containers (Pandoc fenced divs).
    divs: bool = false,
    /// Definition lists (`Term` / `: definition`) and `: caption` paragraphs.
    deflists: bool = false,
    /// `[@id]` cross-references.
    xrefs: bool = false,
    _reserved: u19 = 0,

    pub const commonmark: Options = .{ .tables = false, .strikethrough = false, .tasklists = false, .autolinks = false };
    pub const gfm: Options = .{};
    /// GFM plus the note-taking extensions: math, wiki links, callouts,
    /// frontmatter and footnotes. Not the docma structural extensions.
    pub const all: Options = .{ .math = true, .wikilinks = true, .callouts = true, .frontmatter = true, .footnotes = true };
    /// The docma dialect: GFM, math, callouts, frontmatter, footnotes, and
    /// the structural extensions (attributes, divs, deflists/captions,
    /// xrefs and citations).
    pub const docma: Options = .{ .math = true, .callouts = true, .frontmatter = true, .footnotes = true, .attributes = true, .divs = true, .deflists = true, .xrefs = true };
};
