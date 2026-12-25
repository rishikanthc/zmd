// ---- zmd hooks: a style redefines these after the prelude.
#let zmd-document(title: none, author: (), body) = {
  set document(title: title, author: author)
  body
}
#let zmd-title(title: none, subtitle: none, authors: (), date: none) = {
  if title != none { align(center, text(1.6em, strong(title))) }
  if subtitle != none { align(center, text(1.15em, subtitle)) }
  if authors.len() > 0 { align(center, authors.join(", ")) }
  if date != none { align(center, date) }
}
#let zmd-heading(level, num: none, kicker: none, attrs: (:), body) = heading(level: level, numbering: none, if num == none { body } else [#num#h(0.6em)#body])
#let zmd-block(name, classes: (), attrs: (:), title: none, body) = block(width: 100%, { if title != none { strong(title); parbreak() }; body })
#let zmd-span(classes, body) = body
#let zmd-callout(kind, title, body) = block(width: 100%, inset: (left: 1em, y: 0.4em), stroke: (left: 1pt + gray), { strong(title); parbreak(); body })
#let zmd-quote(body) = quote(block: true, body)
#let zmd-math(tex, display: false) = if display { align(center, raw(tex)) } else { raw(tex) }
#let zmd-equation(num: none, caption: none, attrs: (:), body) = block(width: 100%, { body; if caption != none { align(center, text(0.9em, caption)) } })
#let zmd-figure(num: none, caption: none, attrs: (:), body) = figure(body, numbering: none, caption: if caption != none { if num != none [Figure #num. #caption] else { caption } })
#let zmd-cell(classes: (), rowspan: 1, colspan: 1, body) = table.cell(rowspan: rowspan, colspan: colspan, body)
#let zmd-table(num: none, caption: none, columns: 1, classes: (), attrs: (:), body) = figure(body, numbering: none, kind: table, caption: if caption != none { figure.caption(position: top, if num != none [Table #num. #caption] else { caption }) })
#let zmd-code(lang, text) = raw(text, lang: lang, block: true)
#let zmd-svg(src) = image(bytes(src), format: "svg", width: 100%)
// a drawn diagram at its own size (an SVG's px are CSS px, 0.75pt), up to the line's
#let zmd-diagram(src) = layout(size => {
  let w = measure(image(bytes(src), format: "svg")).width * 0.75
  align(center, image(bytes(src), format: "svg", width: calc.min(w, size.width)))
})
#let zmd-image(path, alt: none, width: auto, inline: false) = if inline { box(image(path, alt: alt, width: width)) } else { image(path, alt: alt, width: width) }
#let zmd-image-missing(path, alt: none, inline: false) = box(stroke: 0.5pt + gray, inset: 4pt)[#if alt != none { alt } else { raw(path) }]
#let zmd-hr() = line(length: 100%, stroke: 0.5pt)
#let zmd-task(checked) = if checked [☒] else [☐]
#let zmd-references(body) = { heading(level: 2, numbering: none)[References]; body }
#show: zmd-document.with(title: "Internals", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Internals], authors: ([Rishikanth Chandrasekaran], ))

How the parser and incremental re\-parse work. The README covers usage.

#zmd-heading(2, num: "01", attrs: (:))[The node array] <s1>

One array of 36\-byte nodes in #strong[pre\-order];: a node's descendants follow it contiguously, its first child is the next element, and #raw("next"); links siblings. A full traversal is a loop; a subtree is an index range. No pointers, so the array crosses the C ABI zero\-copy.

#zmd-code("c", "typedef struct ZmdNode {\n    uint16_t kind, flags;\n    uint32_t parent, next;        // ZMD_NONE = none\n    uint32_t off, len;            // content:  \"bold\"            heading text, link label …\n    uint32_t outer_off, outer_len;// outer:    \"**bold**\"        markup included\n    uint32_t aux_off, aux_len;    // URL, code info string, label, task box \"[ ]\"\n} ZmdNode;")

#raw("outer − content"); is exactly the markup an editor dims. A task item's #raw("aux"); is its #raw("[ ]"); box, so toggling a checkbox is a one\-byte edit at a known offset. Code\/math\/HTML blocks have one #raw("text"); child per line; code spans have one per line too, so wrapped content inside quotes and lists stays exact.

Node kinds and flags: #link("https://github.com/rishikanthc/zmd/blob/main/include/zmd.h")[#raw("include/zmd.h");]; (C), #link("https://github.com/rishikanthc/zmd/blob/main/src/node.zig")[#raw("src/node.zig");]; (Zig), #link("https://github.com/rishikanthc/zmd/blob/main/Sources/Zmd/Node.swift")[#raw("Sources/Zmd/Node.swift");]; (Swift).

#zmd-heading(2, num: "02", attrs: (:))[Parsing] <s2>

Two phases, both linear:

#enum(tight: false,
  [#strong[Blocks]; (#raw("src/syntax/block.zig");) — line by line, cmark\-style: continue open containers, let code\-like leaves take the line, open new blocks, add the rest to a paragraph. A column\-aware line cursor consumes indentation incrementally (tabs split correctly) and caches its measurement, so nothing is rescanned per container. Leaves are materialized when they close, which keeps the scratch tree in pre\-order. Nesting is capped at 96 containers.],
  [#strong[Inlines]; (#raw("src/syntax/inline.zig");) — per paragraph, three passes:

#list(tight: true,
  [#emph[scan];: skip plain text 16 bytes at a time (SIMD), record marks (delimiter runs, brackets) and resolve atoms on the spot (code spans, math, autolinks, raw HTML, entities, escapes, line breaks);],
  [#emph[resolve];: links via a bracket stack, emphasis via CommonMark's delimiter algorithm with #raw("openers_bottom");;],
  [#emph[emit];: events in position order, gaps filled with text.],
)

Nothing scans ahead for a closer: code spans and #raw("$"); math pair through a precomputed "next run of this length" table, #raw("\\(…\\)");\/comments\/PIs use monotone finders, and every other look\-ahead stops at a delimiter or line end.
],
)

Emission writes block and inline nodes into one pre\-order array; the HTML renderer is a single loop over it with an explicit stack.

#zmd-heading(2, num: "03", attrs: (:))[Incremental editing] <s3>

#raw("Document.edit"); (C: #raw("zmd_doc_edit");, Swift: #raw("replace");) re\-parses only what an edit can have changed (#raw("src/parser.zig");, contract in #raw("src/incremental.zig");):

#list(tight: true,
  [The block pass records #strong[sync points];: places where everything before is final and everything after follows from the text after it plus a small state. #emph[Clean]; points are line starts where only the document is open and nothing is being built. #emph[Item]; points are where an item of a top\-level list opens (the item before it closed), with the list's state. #emph[Line]; points are line starts inside a top\-level quote, #raw(":::"); div or footnote with nothing being built, with the container's state.],
  [An edit restarts at the last sync point before it (an item point only if its line is untouched: its marker is what made it an item), with the open list, quote, div or footnote restored. It stops at the first sync point after the edit that the old parse also had, in the same state and the same container. From there the old parse holds. An unclosed fence runs to the end of the file, as it should; a #raw("---"); under a paragraph reaches back to the paragraph's start, because inside a paragraph nothing is final.],
  [The re\-parsed nodes replace the old ones. The nodes after them move: node indices by the change in count, offsets by the edit, each offset by where it points (a reference link's destination moves with its definition). The container around them gets its new length (and flags: a blank line between items makes a list loose).],
  [An edit within the frontmatter (its closing line included) re\-parses just the frontmatter, if it still closes on the same line: it is its lines, and nothing after it depends on them.],
  [Two things aren't local and take a full parse: a link reference definition in the re\-parsed region (any link may use it) and frontmatter that might be opening or closing.],
)

Each edit reports a #strong[change]; (#raw("ZmdChange"); \/ #raw("MarkdownChange");): the node slice and byte range it re\-parsed, before and after, and the container it sits in. It is a run of whole sibling blocks (top\-level blocks, or children of one top\-level container); outside it only the document node's length, the container's length, flags and #raw("next");, and the #raw("next"); link of the sibling before it differ from the old parse moved by the edit. An editor restyles #raw("doc.nsRange(change.range)"); (and the container's markup) and nothing else.

#strong[Cost of a keystroke]; (#raw("zig build bench-typing && zig-out/bin/zmd-typing bench/corpus/*.md");: a word typed and backspaced a key at a time at 300 places, structural extensions enabled, wiki links disabled, Apple M4 Pro). Median µs per keystroke, full re\-parse → incremental:

#zmd-table(columns: 4, classes: (), attrs: (:), table(
  columns: 4,
  align: (left, left, left, left, ),
  table.header([corpus], [20 KB], [200 KB], [whole file], ),
  [real\-docs], [23\.9 → #strong[1\.0];], [268 → #strong[8\.6];], [1633 → #strong[40\.9]; (756 KB)], 
  [local], [28\.9 → #strong[1\.3];], [309 → #strong[10\.3];], [7011 → #strong[132]; (4.1 MB)], 
  [notes], [46\.8 → #strong[1\.6];], [480 → #strong[10\.5];], [2550 → #strong[51\.4]; (1 MB)], 
  [prose], [8\.4 → #strong[0\.6];], [97 → #strong[3\.8];], [516 → #strong[16\.8]; (1 MB)], 
  [inline], [104 → #strong[3\.5];], [1116 → #strong[21\.9];], [6280 → #strong[104]; (1 MB)], 
  [one long list], [75 → #strong[2\.3];], [798 → #strong[21\.5]; (219 KB)], [], 
))

Over 99% of keystrokes re\-parse incrementally, typically 0.01–6% of the text. What remains at large sizes is moving the nodes after the edit, a linear memory pass that doesn't parse anything.

#strong[Checked against full parses.]; #raw("zig build fuzz-edit && zig-out/bin/zmd-fuzz-edit SECONDS SEED corpus/*.md"); runs random editing sessions (typing, deleting, pasted Markdown tokens, random bytes, split #raw("\\r\\n"); and UTF\-8) and after every edit compares the nodes, the clean points, the top\-level index and the link definitions with a full parse, and checks the change report. A third of its documents are made of lists, quotes, divs and footnotes. A 5 × 2\-minute run (110 million edits) is clean. In debug builds #raw("Document"); does the same check itself after every incremental edit. #raw("zmd-repro-edit"); replays a failure.
