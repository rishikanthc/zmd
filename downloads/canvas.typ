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
#show: zmd-document.with(title: "Markdown canvases", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Markdown canvases], authors: ([Rishikanth Chandrasekaran], ))

A #strong[Markdown canvas]; is an infinite\-canvas document (cards placed on a 2\-D plane, joined by edges) stored as one ordinary Markdown file:

#list(tight: true,
  [the #strong[body]; is plain Markdown holding every text card's content, readable and editable in any Markdown editor;],
  [one #strong[frontmatter key];, #raw("canvas:");, holds the layout: positions, sizes, colors, edges, and where each card's Markdown sits in the body.],
)

The layout is #link("https://jsoncanvas.org/spec/1.0/")[JSON Canvas 1.0]; (the format of Obsidian's #raw(".canvas"); files) with one change: a text node points into the body by byte range instead of carrying its text. A Markdown canvas and a #raw(".canvas"); file can therefore represent the same canvas data. Conversion preserves node content, geometry, edges, and extension fields, rather than JSON whitespace or key formatting. The #raw("canvas:"); envelope and byte ranges are zmd's storage extension; they are not part of the JSON Canvas 1.0 specification.

zmd supplies the data model, editing operations, and conversion tools. Your application supplies the canvas interface and drawing code.

#zmd-heading(2, num: "01", attrs: (:))[Try a canvas] <s1>

Download the #link("https://rishikanthc.com/apps/zmd/examples/project.canvas")[two\-card JSON Canvas example];, then run:

#zmd-code("sh", "zmd canvas from-canvas project.canvas > project.md\nzmd canvas inspect project.md\nzmd canvas to-canvas project.md > roundtrip.canvas")

The first command moves text\-card content into the Markdown body and stores layout in frontmatter. The last command puts that content back into JSON Canvas text nodes. Compare parsed JSON objects when checking the round trip.

The website build runs this conversion for you: #link("https://rishikanthc.com/apps/zmd/examples/project.md")[download the Markdown canvas];. Open it in a text editor to see the cards' content. For spatial editing, load it through the canvas API and render the nodes and edges in your own application.

#zmd-heading(2, num: "02", attrs: (:))[How content and layout fit together] <s2>

#zmd-code("markdown", "---\ncanvas: jc1.lZBNDoMgEEbvMmsWCNJY9t32AoYFFRSTVhokVWO4e8fW9Cdx0a6Yj8y8zLwZbiAzAk73DiTstC2s5oIzYWpR1ECg88b2IMsZWoMdOsO_OF0t1tGOEdOIBEoJTCDZ8g6tiQjjDGtn28ZFbCgwBN01OFdSwqhKZCWe2BZR_ESs_NkHnMvhTWfsC1_xLfz-r4VFTrJcJUXAmubThl1s1MFfjmjpZcev6XmZP3QPcSH4AZJKdw\n---\n# Alpha\n\nFirst node.\n\n- a list\n- in a card\n\n<!-- -->\n\n- another list")

Decoded (#raw("zmd canvas inspect");), the value is:

#zmd-code("json", "{\"v\":1,\"hash\":\"6ae8ea35325df58f\",\n \"nodes\":[\n  {\"id\":\"a1\",\"type\":\"text\",\"x\":100,\"y\":200,\"width\":320,\"height\":180,\"range\":[0,20]},\n  {\"id\":\"b2\",\"type\":\"text\",\"x\":500,\"y\":200,\"width\":320,\"height\":180,\"color\":\"4\",\"range\":[22,20]},\n  {\"id\":\"c3\",\"type\":\"text\",\"x\":900,\"y\":200,\"width\":320,\"height\":180,\"range\":[54,14]}],\n \"edges\":[{\"id\":\"e1\",\"fromNode\":\"a1\",\"toNode\":\"b2\",\"toEnd\":\"arrow\"}]}")

#raw("a1"); is body bytes #raw("[0, 20)"); (#raw("# Alpha\\n\\nFirst node.");), #raw("b2"); is #raw("[22, 42)");. The #raw("<!-- -->"); between the two lists isn't part of either card. It keeps other Markdown readers from merging them into one list (see #link("https://rishikanthc.com/apps/zmd/canvas.html#writing-the-body")[Writing the body];).

Out of scope: reconciling a body edited outside a canvas editor. A reader detects that case (the body hash) and refuses or falls back; it doesn't try to recover the layout.

#zmd-heading(2, num: "03", attrs: (:))[The file] <s3>

The keywords MUST, SHOULD and MAY are as in RFC 2119.

#strong[Frontmatter.]; The file starts with a line #raw("---"); (trailing spaces allowed) and the frontmatter runs to the next line that is #raw("---"); or #raw("...");. If there is no closing line, there's no frontmatter (and no canvas).

#strong[The #raw("canvas:"); key]; is a frontmatter line starting, at column 0, with #raw("canvas:"); followed by a space, a tab or the end of the line. Its value is the rest of that line, plus every following line that is indented or blank. So any of these YAML forms works:

#zmd-code("yaml", "canvas: jc1.AbC…                 # plain\ncanvas: \"jc1.AbC…\"               # quoted\ncanvas: |-                       # a block, for wrapping long values\n  jc1.AbC…\n  …")

A reader reduces the value to the bare string by dropping whitespace, quotes (#raw("\"");, #raw("'");), a leading block indicator (#raw("|");, #raw(">");, with #raw("-");\/#raw("+");\/digits) and #raw("#"); comments to the end of a line. None of those characters can occur in the encoded string. Writers SHOULD emit the plain one\-line form (zmd wraps on request). Other frontmatter keys are the user's, and a writer MUST leave them as they are.

#strong[The body]; is every byte after the line break that ends the closing frontmatter line. All offsets are UTF\-8 byte offsets from the start of the body, never from the start of the file: the value's length changes on every save, so file offsets would never be stable.

#zmd-heading(2, num: "04", attrs: (:))[The value] <s4>

#zmd-code(none, "canvas-value = \"jc1.\" base64url( deflate-raw( payload-json ) )")

#list(tight: true,
  [#raw("jc1."); names the codec (version 1). A reader MUST reject a codec tag it doesn't know. The #raw("."); can't occur in base64url, so the tag is never ambiguous.],
  [base64url is RFC 4648 §5 (#raw("A–Z a–z 0–9 - _");) without padding. Readers SHOULD tolerate trailing #raw("=");.],
  [deflate\-raw is RFC 1951 with no zlib or gzip framing (what a browser's #raw("DecompressionStream(\"deflate-raw\")"); reads).],
  [payload\-json is UTF\-8 JSON as below.],
  [Readers SHOULD cap the decompressed size (zmd: 64 MiB by default).],
)

#zmd-heading(2, num: "05", attrs: (:))[The payload] <s5>

The payload is a JSON Canvas 1.0 document (#raw("nodes");, #raw("edges");, with their fields as that spec defines them), with these differences:

#zmd-table(columns: 3, classes: (), attrs: (:), table(
  columns: (27.0fr, 13.0fr, 50.0fr, ),
  align: (left, left, left, ),
  table.header([Key], [Where], [], ),
  [#raw("\"v\": 1");], [top level], [REQUIRED. The payload version. Readers MUST reject one they don't support.], 
  [#raw("\"hash\": \"…\"");], [top level], [OPTIONAL (writers SHOULD include it). 16 lowercase hex digits: the first 8 bytes of SHA\-256 of the body.], 
  [#raw("\"range\": [start, length]");], [text nodes], [Takes the place of #raw("\"text\"");: the node's Markdown is #raw("body[start, start+length)");. Non\-negative integers.], 
))

The ranges:

#list(tight: true,
  [MUST lie within the body, MUST start and end on UTF\-8 character boundaries, and MUST NOT overlap. They may come in any order.],
  [Body bytes outside every range are #strong[separators];. They belong to no node, and a reader MUST ignore them.],
  [A text node MAY carry #raw("\"text\""); inline instead of a range (a reader accepts it; writers SHOULD use ranges). Nodes of other types never have a range.],
)

The rest follows JSON Canvas:

#list(tight: true,
  [The order of #raw("nodes"); is z\-order (first \= bottom).],
  [Ids are unique among nodes, and unique among edges.],
  [An edge's #raw("fromNode");\/#raw("toNode"); MUST name existing nodes.],
  [JSON Canvas 1.0 specifies integer #raw("x");, #raw("y");, #raw("width");, and #raw("height");. zmd also accepts finite fractional geometry; use integers when exchanging files with applications that enforce the standard strictly.],
  [Keys a reader doesn't know (on the canvas, a node or an edge) MUST be kept on a round trip. That is how applications extend the format, for example #raw("\"x-myapp\": {...}");.],
  [Node types JSON Canvas doesn't define are kept with their fields.],
)

The body order of text nodes is independent of z\-order. Writers SHOULD put them in reading order (zmd: top to bottom, then left to right, unless the application passes an order).

#zmd-heading(2, num: "06", attrs: (:))[Reading] <s6>

#enum(tight: true,
  [Split the file. With no #raw("canvas:"); key, the file is plain Markdown. zmd opens it as a canvas of one text node holding the whole body.],
  [Decode the value. A malformed value is an error.],
  [If #raw("hash"); is present and doesn't match the body, the body was edited outside a canvas editor. A reader SHOULD report this rather than slice stale ranges (zmd: #raw("error.CanvasStale");, unless told not to check).],
  [Validate the ranges, then slice each text node's Markdown out of the body.],
)

Each text node is its own Markdown document: parse it alone. The body as a whole is for other Markdown readers.

#zmd-heading(2, num: "07", attrs: (:))[Writing the body] <s7>

The writer controls the separators, so it can make the body read correctly everywhere. These rules are what zmd does. Readers don't depend on them; they only ignore separators.

#list(tight: true,
  [Text nodes follow each other separated by at least one blank line. The body ends with a line break.],
  [When a blank line isn't enough to keep two neighbors apart, the writer inserts a #strong[breaker];: an empty HTML comment block, #raw("<!-- -->");, between blank lines. This happens with a list followed by a list, an indented paragraph after a list or footnote (it would continue the item), or two indented code blocks in a row.],
  [When a node leaves a construct open at its end, the writer appends the #strong[closer]; to the separator. Open constructs are a code fence, a #raw("$$"); or #raw("\\["); math block, an HTML block of start condition 1–5 (#raw("</pre>");, #raw("-->");, #raw("?>");, #raw(">");, #raw("]]>");), or #raw(":::"); divs (innermost first). The node's own text stays as it was; inside a canvas the node is parsed alone, where the construct simply runs to its end.],
  [zmd chooses the lightest separator that works and checks the result by parsing. For every node, the joined body must parse into exactly the node's own top\-level blocks, and no block may run into the next node. A node that can't be kept apart (rare, pathological input) is reported (#raw("not_portable");) and still saved. Nothing is lost, because a canvas reader parses each node alone.],
)

#zmd-heading(2, num: "08", attrs: (:))[Exporting canvas content] <s8>

#raw("canvas to-canvas"); exports the layout and card content as JSON Canvas. The ordinary #raw("--to html");, #raw("--to docx");, and other document exporters render the Markdown body as a linear document; they do not draw the spatial canvas or its edges. To export a specific card, pass that card's Markdown to the document exporter. A spatial diagram export requires an application\-level renderer.

The format's hash detects a body that no longer matches saved ranges; it is not an authenticity check. Edit through #raw("Model"); or #raw("MarkdownCanvas"); when you need to preserve the layout, and surface stale\-layout errors to the user.

#zmd-heading(2, num: "09", attrs: (:))[Versioning] <s9>

The codec tag (#raw("jc1.");) versions the encoding; #raw("\"v\""); versions the payload schema. A more compact encoding (a binary payload, another compressor) gets a new tag and leaves existing files readable.

#zmd-heading(2, num: "10", attrs: (:))[In zmd] <s10>

#raw("zmd.canvas"); (#raw("src/canvas/");) is the core. It does no I\/O and reads no clock, so it builds for wasm32\-freestanding.

#zmd-table(columns: 2, classes: (), attrs: (:), table(
  columns: (13.0fr, 77.0fr, ),
  align: (left, left, ),
  table.header([], [], ),
  [#raw("format");], [#raw("Canvas");\/#raw("Node");\/#raw("Edge");, #raw("decode");\/#raw("encode"); (#raw("jc1.");), #raw("parseJson");\/#raw("writeJson"); (payload or JSON Canvas form), #raw("bodyHash");], 
  [#raw("file");], [#raw("split"); (frontmatter, key, body), #raw("load");, #raw("save"); (body in reading order, separators, ranges, hash, the key written into the existing frontmatter)], 
  [#raw("jsoncanvas");], [#raw(".canvas"); ⇄ canvas ⇄ Markdown canvas], 
  [#raw("Model");], [the live canvas an editor holds: nodes in z\-order, edges, one #raw("zmd.Document"); per text node (incremental re\-parse on every edit); #raw("load");, #raw("save");, #raw("addNode");, #raw("setNode");, #raw("setRect");, #raw("editText");, #raw("moveNode");, #raw("addEdge");, …], 
))

#zmd-code("zig", "var diag: zmd.canvas.Diagnostic = .{};\nconst m = try zmd.canvas.Model.load(gpa, bytes, .all, .{}, &diag);\ndefer m.destroy();\n_ = try m.editText(i, at, del, \"typed\");          // → zmd.Change, as Document.edit\ntry m.setRect(i, x, y, w, h);\nconst saved = try m.save(arena, .{}, &diag);       // saved.bytes: the .md file")

#list(tight: true,
  [#strong[C]; (#raw("include/zmd.h");): #raw("ZmdCanvas"); with #raw("zmd_canvas_load");\/#raw("_save");\/ #raw("_node");\/#raw("_add_node");\/#raw("_set_rect");\/#raw("_add_edge");\/…; #raw("zmd_canvas_node_doc"); returns the text node's #raw("ZmdDoc*");, edited with the usual #raw("zmd_doc_*"); calls.],
  [#strong[Swift];: #raw("MarkdownCanvas");, where #raw("document(at:)"); is the card's #raw("MarkdownDocument");. These live objects are not thread\-safe; serialize edits and saves in the host application.],
  [#strong[wasm];: an app writes its own shim around #raw("zmd.canvas.Model");, as mdpad does around #raw("zmd.Document");. #raw("Examples/canvas-wasm/"); is a reference shim with a Node smoke test (#raw("zig build test-canvas-wasm");).],
  [#strong[CLI];: #raw("zmd canvas inspect FILE.md");, #raw("zmd canvas to-canvas FILE.md");, #raw("zmd canvas from-canvas FILE.canvas");.],
  [#strong[Fuzzer];: #raw("zig build fuzz-canvas && zig-out/bin/zmd-fuzz-canvas SECONDS"); (lossless, idempotent round trips; mutated input fails cleanly).],
)
