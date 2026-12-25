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
#show: zmd-document.with(title: "Customizing exports", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Customizing exports], authors: ([Rishikanth Chandrasekaran], ))

Keep Markdown as the source of truth while giving each output an appropriate presentation. zmd exporters expose hooks for named containers, blocks, inline nodes, and the document frame.

#zmd-heading(2, num: "01", attrs: (:))[A real example from this site] <s1>

The note below is not hardcoded into the page template. It starts as a named container in Markdown:

#zmd-code("markdown", "::: note\nOne source, with a presentation chosen by the exporter.\n:::")

#zmd-block("note", classes: (), attrs: (:))[
One source, with a presentation chosen by the exporter.
]

The documentation renderer registers a handler for the container name #raw("note");:

#zmd-code("zig", "fn note(_: ?*anyopaque, w: *html.Writer, i: u32) anyerror!void {\n    try w.raw(\"<aside class=\\\"doc-note\\\" aria-label=\\\"Note\\\">\");\n    try w.blocks(i);\n    try w.raw(\"</aside>\\n\");\n}\n\nconst extension: html.Extension = .{\n    .containers = &.{.{ .name = \"note\", .render = note }},\n};\nconst output = try html.render(arena, &doc, .{\n    .extensions = &.{extension},\n    .highlight = true,\n});")

The shipped renderer also adds the small “NOTE” label. #link("https://github.com/rishikanthc/zmd/blob/main/docs/site/render.zig")[Read the complete renderer]; to see the working implementation compiled for every documentation build.

The download exports intentionally use the default exporters. Compare this styled note with the standalone HTML download to see the difference between shared content and a custom rendering layer.

#zmd-heading(2, num: "02", attrs: (:))[Choose a hook] <s2>

#zmd-table(columns: 2, classes: (), attrs: (:), table(
  columns: 2,
  align: (left, left, ),
  table.header([Hook], [Typical use], ),
  [Named container], [Render a #raw("::: note");, card, or domain\-specific block], 
  [Block], [Replace or wrap a heading, code block, or other block], 
  [Inline], [Customize an inline construct], 
  [Document], [Supply a document frame or preamble], 
))

Extensions run in order. The first handler that accepts a node wins. Block and inline hooks return #raw("true"); when handled and #raw("false"); to let the default rendering proceed.

#zmd-heading(2, num: "03", attrs: (:))[Wrap the default safely] <s3>

Call #raw("w.defaultBlock(i)"); to reuse the default renderer for the current node. Call #raw("w.blocks(i)"); to render its children through the extension machinery.

Do not call #raw("w.block(i)"); from the handler for that same node: it re\-enters the hook and can recurse indefinitely.

#zmd-heading(2, num: "04", attrs: (:))[Style each format appropriately] <s4>

For HTML, use a stylesheet and semantic elements. The HTML exporter can also emit syntax\-highlighting tokens with #raw("highlight = true");.

For LaTeX, the exporter emits hook macros such as #raw("zmdblock"); and #raw("zmdspan");; a style package can define their appearance. Other formats have their own options and writer types. An HTML extension is not automatically a DOCX or EPUB theme.

The #link("https://rishikanthc.com/apps/zmd/exporter-api.html")[Exporter API]; documents the shared extension contract, LaTeX hooks, resource callbacks, and the steps for adding a new format.

#zmd-heading(2, num: "05", attrs: (:))[Rebuild these docs] <s5>

From a checkout with Zig 0.17.1 and Python 3:

#zmd-code("sh", "zig build docs-render -Doptimize=ReleaseFast\nzig build -Doptimize=ReleaseFast\npython3 scripts/build-docs.py\npython3 -m http.server 8080 --directory dist/docs")

Open #raw("http://localhost:8080");. The build compiles this site's custom HTML renderer and generates all six downloads from each page's Markdown. Python assembles the navigation and writes files; zmd does the Markdown parsing and document export.
