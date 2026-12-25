---
title: "Parsing and editing"
author: Rishikanth Chandrasekaran
---

zmd keeps the source text and syntax structure connected. That makes it useful for highlighting, outlines, selections, and applications that edit Markdown directly.

## Parse a document

A reusable parser writes nodes into a flat array. This Zig example assumes an allocator named `gpa` and source bytes named `src`:

```zig
var parser = zmd.Parser.init(gpa);
defer parser.deinit();
var nodes: std.ArrayList(zmd.Node) = .empty;
defer nodes.deinit(gpa);
try parser.parse(src, .gfm, &nodes);
```

Choose `.commonmark`, `.gfm`, `.all`, or a custom options value to control syntax. Enable only the extensions your application intends to support.

The `all` preset enables every supported extension: GFM plus math, wiki links, callouts, frontmatter, footnotes, attributes, fenced containers, definition lists, captions, and cross-references. Resolved documents use this preset by default; applications can supply their own parse options.

The same preset is available as `--all` in the CLI, `ZMD_OPT_ALL` in C, and `MarkdownOptions.all` in Swift. Individual extension flags remain independent of any preset.

## Understand source ranges

Each node has a content range and an outer range. For `**bold**`, the content range covers `bold`, while the outer range includes the asterisks. An editor can style the text and its surrounding markup separately.

Offsets are UTF-8 byte offsets. Do not use them as JavaScript string indices or UTF-16 offsets without conversion. The Swift bindings include helpers for TextKit ranges.

Nodes are stored in pre-order. Descendants follow their parent contiguously, and sibling links let you traverse without allocating a separate object graph.

## Apply an incremental edit

A live document owns the text and parser state:

```zig
const doc = try zmd.Document.create(gpa, src, .gfm);
defer doc.destroy();
const change = try doc.edit(offset, deleted_len, "inserted text");
```

The change report identifies the nodes and byte range that were re-parsed. Use that report to update the affected styling or view state. Do not assume an edit changes only the line containing the cursor.

## Know when a full parse happens

Some edits affect structure beyond their immediate block. An edit beside a link reference definition, or one that may open or close frontmatter, can trigger a full parse. Nested containers also limit how narrowly zmd can resume parsing.

These are correctness decisions. Incremental parsing must produce the same document as a fresh parse. The edit fuzzer checks that equivalence over random edit sequences.

## Try a live application

[Open mdpad](https://mdpad.ink/) to try live editing, preview, formatting, and incremental parsing in a working application.

For the exact change-report contract and parser architecture, see [Parser internals](https://rishikanthc.com/apps/zmd/internals.html).
