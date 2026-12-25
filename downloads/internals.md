---
title: "Internals"
author: Rishikanth Chandrasekaran
---

How the parser and incremental re-parse work. The README covers usage.

## The node array

One array of 36-byte nodes in **pre-order**: a node's descendants follow it
contiguously, its first child is the next element, and `next` links siblings.
A full traversal is a loop; a subtree is an index range. No pointers, so the
array crosses the C ABI zero-copy.

```c
typedef struct ZmdNode {
    uint16_t kind, flags;
    uint32_t parent, next;        // ZMD_NONE = none
    uint32_t off, len;            // content:  "bold"            heading text, link label …
    uint32_t outer_off, outer_len;// outer:    "**bold**"        markup included
    uint32_t aux_off, aux_len;    // URL, code info string, label, task box "[ ]"
} ZmdNode;
```

`outer − content` is exactly the markup an editor dims. A task item's `aux`
is its `[ ]` box, so toggling a checkbox is a one-byte edit at a known offset.
Code/math/HTML blocks have one `text` child per line; code spans have one per
line too, so wrapped content inside quotes and lists stays exact.

Node kinds and flags: [`include/zmd.h`](https://github.com/rishikanthc/zmd/blob/main/include/zmd.h) (C),
[`src/node.zig`](https://github.com/rishikanthc/zmd/blob/main/src/node.zig) (Zig), [`Sources/Zmd/Node.swift`](https://github.com/rishikanthc/zmd/blob/main/Sources/Zmd/Node.swift) (Swift).

## Parsing

Two phases, both linear:

1. **Blocks** (`src/syntax/block.zig`) — line by line, cmark-style: continue open
   containers, let code-like leaves take the line, open new blocks, add the
   rest to a paragraph. A column-aware line cursor consumes indentation
   incrementally (tabs split correctly) and caches its measurement, so nothing
   is rescanned per container. Leaves are materialized when they close, which
   keeps the scratch tree in pre-order. Nesting is capped at 96 containers.
2. **Inlines** (`src/syntax/inline.zig`) — per paragraph, three passes:
   - *scan*: skip plain text 16 bytes at a time (SIMD), record marks
     (delimiter runs, brackets) and resolve atoms on the spot (code spans,
     math, autolinks, raw HTML, entities, escapes, line breaks);
   - *resolve*: links via a bracket stack, emphasis via CommonMark's delimiter
     algorithm with `openers_bottom`;
   - *emit*: events in position order, gaps filled with text.

   Nothing scans ahead for a closer: code spans and `$` math pair through a
   precomputed "next run of this length" table, `\(…\)`/comments/PIs use
   monotone finders, and every other look-ahead stops at a delimiter or line
   end.

Emission writes block and inline nodes into one pre-order array; the HTML
renderer is a single loop over it with an explicit stack.

## Incremental editing

`Document.edit` (C: `zmd_doc_edit`, Swift: `replace`) re-parses only what an
edit can have changed (`src/parser.zig`, contract in `src/incremental.zig`):

- The block pass records **sync points**: places where everything before is
  final and everything after follows from the text after it plus a small
  state. *Clean* points are line starts where only the document is open and
  nothing is being built. *Item* points are where an item of a top-level
  list opens (the item before it closed), with the list's state. *Line*
  points are line starts inside a top-level quote, `:::` div or footnote with
  nothing being built, with the container's state.
- An edit restarts at the last sync point before it (an item point only if
  its line is untouched: its marker is what made it an item), with the open
  list, quote, div or footnote restored. It stops at the first sync point
  after the edit that the old parse also had, in the same state and the same
  container. From there the old parse holds. An unclosed fence runs to the
  end of the file, as it should; a `---` under a paragraph reaches back to
  the paragraph's start, because inside a paragraph nothing is final.
- The re-parsed nodes replace the old ones. The nodes after them move: node
  indices by the change in count, offsets by the edit, each offset by where it
  points (a reference link's destination moves with its definition). The
  container around them gets its new length (and flags: a blank line between
  items makes a list loose).
- An edit within the frontmatter (its closing line included) re-parses just
  the frontmatter, if it still closes on the same line: it is its lines, and
  nothing after it depends on them.
- Two things aren't local and take a full parse: a link reference
  definition in the re-parsed region (any link may use it) and frontmatter
  that might be opening or closing.

Each edit reports a **change** (`ZmdChange` / `MarkdownChange`): the node
slice and byte range it re-parsed, before and after, and the container it
sits in. It is a run of whole sibling blocks (top-level blocks, or children
of one top-level container); outside it only the document node's length,
the container's length, flags and `next`, and the `next` link of the sibling
before it differ from the old parse moved by the edit. An editor restyles
`doc.nsRange(change.range)` (and the container's markup) and nothing else.

**Cost of a keystroke** (`zig build bench-typing && zig-out/bin/zmd-typing
bench/corpus/*.md`: a word typed and backspaced a key at a time at 300 places,
structural extensions enabled, wiki links disabled, Apple M4 Pro). Median µs per keystroke, full re-parse →
incremental:

| corpus | 20 KB | 200 KB | whole file |
|---|---|---|---|
| real-docs | 23.9 → **1.0** | 268 → **8.6** | 1633 → **40.9** (756 KB) |
| local | 28.9 → **1.3** | 309 → **10.3** | 7011 → **132** (4.1 MB) |
| notes | 46.8 → **1.6** | 480 → **10.5** | 2550 → **51.4** (1 MB) |
| prose | 8.4 → **0.6** | 97 → **3.8** | 516 → **16.8** (1 MB) |
| inline | 104 → **3.5** | 1116 → **21.9** | 6280 → **104** (1 MB) |
| one long list | 75 → **2.3** | 798 → **21.5** (219 KB) | |

Over 99% of keystrokes re-parse incrementally, typically 0.01–6% of the
text. What remains at large sizes is moving the nodes after the edit, a
linear memory pass that doesn't parse anything.

**Checked against full parses.** `zig build fuzz-edit && zig-out/bin/zmd-fuzz-edit
SECONDS SEED corpus/*.md` runs random editing sessions (typing, deleting,
pasted Markdown tokens, random bytes, split `\r\n` and UTF-8) and after every
edit compares the nodes, the clean points, the top-level index and the link
definitions with a full parse, and checks the change report. A third of
its documents are made of lists, quotes, divs and footnotes. A 5 × 2-minute
run (110 million edits) is clean. In debug builds `Document` does the same
check itself after every incremental edit. `zmd-repro-edit` replays a
failure.
