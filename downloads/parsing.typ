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
#show: zmd-document.with(title: "Parsing and editing", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Parsing and editing], authors: ([Rishikanth Chandrasekaran], ))

zmd keeps the source text and syntax structure connected. That makes it useful for highlighting, outlines, selections, and applications that edit Markdown directly.

#zmd-heading(2, num: "01", attrs: (:))[Parse a document] <s1>

A reusable parser writes nodes into a flat array. This Zig example assumes an allocator named #raw("gpa"); and source bytes named #raw("src");:

#zmd-code("zig", "var parser = zmd.Parser.init(gpa);\ndefer parser.deinit();\nvar nodes: std.ArrayList(zmd.Node) = .empty;\ndefer nodes.deinit(gpa);\ntry parser.parse(src, .gfm, &nodes);")

Choose #raw(".commonmark");, #raw(".gfm");, #raw(".all");, or a custom options value to control syntax. Enable only the extensions your application intends to support.

The #raw("all"); preset enables every supported extension: GFM plus math, wiki links, callouts, frontmatter, footnotes, attributes, fenced containers, definition lists, captions, and cross\-references. Resolved documents use this preset by default; applications can supply their own parse options.

The same preset is available as #raw("--all"); in the CLI, #raw("ZMD_OPT_ALL"); in C, and #raw("MarkdownOptions.all"); in Swift. Individual extension flags remain independent of any preset.

#zmd-heading(2, num: "02", attrs: (:))[Understand source ranges] <s2>

Each node has a content range and an outer range. For #raw("**bold**");, the content range covers #raw("bold");, while the outer range includes the asterisks. An editor can style the text and its surrounding markup separately.

Offsets are UTF\-8 byte offsets. Do not use them as JavaScript string indices or UTF\-16 offsets without conversion. The Swift bindings include helpers for TextKit ranges.

Nodes are stored in pre\-order. Descendants follow their parent contiguously, and sibling links let you traverse without allocating a separate object graph.

#zmd-heading(2, num: "03", attrs: (:))[Apply an incremental edit] <s3>

A live document owns the text and parser state:

#zmd-code("zig", "const doc = try zmd.Document.create(gpa, src, .gfm);\ndefer doc.destroy();\nconst change = try doc.edit(offset, deleted_len, \"inserted text\");")

The change report identifies the nodes and byte range that were re\-parsed. Use that report to update the affected styling or view state. Do not assume an edit changes only the line containing the cursor.

#zmd-heading(2, num: "04", attrs: (:))[Know when a full parse happens] <s4>

Some edits affect structure beyond their immediate block. An edit beside a link reference definition, or one that may open or close frontmatter, can trigger a full parse. Nested containers also limit how narrowly zmd can resume parsing.

These are correctness decisions. Incremental parsing must produce the same document as a fresh parse. The edit fuzzer checks that equivalence over random edit sequences.

#zmd-heading(2, num: "05", attrs: (:))[Try a live application] <s5>

#link("https://mdpad.ink/")[Open mdpad]; to try live editing, preview, formatting, and incremental parsing in a working application.

For the exact change\-report contract and parser architecture, see #link("https://rishikanthc.com/apps/zmd/internals.html")[Parser internals];.
