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
#show: zmd-document.with(title: "A Markdown engine for developers", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [A Markdown engine for developers], authors: ([Rishikanth Chandrasekaran], ))

zmd parses Markdown into a source\-mapped syntax tree, updates documents as you edit, and exports resolved content to six formats. It is written in Zig, with C and Swift bindings for application developers.

#zmd-heading(2, num: "01", attrs: (:))[What can I build with zmd?] <s1>

Use the parser when you need to understand a document. Use a live document when you need to edit it. Use the resolved document and exporters when you need to publish it.

#zmd-table(columns: 2, classes: (), attrs: (:), table(
  columns: 2,
  align: (left, left, ),
  table.header([Layer], [What it gives you], ),
  [Parser], [A flat AST, content ranges, and markup ranges in UTF\-8 bytes], 
  [Live document], [Incremental edits and a report of the affected range], 
  [Resolved document], [Shared numbering, cross\-references, citations, and table structure], 
  [Canvases], [JSON Canvas layout with Markdown card content and live editing], 
  [Templates], [Data\-driven Markdown generation with variables, filters, and logic], 
  [Exporters], [HTML, LaTeX, Typst, JSON, EPUB, and DOCX], 
))

The layers can be used independently. A text editor does not need to use the export pipeline, and an export tool does not need to keep a live document.

#zmd-heading(2, num: "02", attrs: (:))[Start with your use case] <s2>

#list(tight: true,
  [#strong[Build an editor.]; Read #link("https://rishikanthc.com/apps/zmd/parsing.html")[Parsing and editing]; for source ranges and incremental updates.],
  [#strong[Build a canvas editor.]; Read #link("https://rishikanthc.com/apps/zmd/canvas.html")[Markdown canvases]; for layout, conversion, and card editing.],
  [#strong[Generate Markdown from data.]; Read #link("https://rishikanthc.com/apps/zmd/templates.html")[Templates]; for the language, custom filters, and export pipeline.],
  [#strong[Publish a document.]; Read #link("https://rishikanthc.com/apps/zmd/exports.html")[Exporting documents]; for the six formats and their trade\-offs.],
  [#strong[Control the output.]; Read #link("https://rishikanthc.com/apps/zmd/customization.html")[Customizing exports]; for renderer hooks and styling.],
  [#strong[Try the command line.]; Follow #link("https://rishikanthc.com/apps/zmd/getting-started.html")[Getting started]; to install and convert your first file.],
)

#zmd-heading(2, num: "03", attrs: (:))[See it in use] <s3>

#link("https://mdpad.ink/")[mdpad]; is a working application demonstrating live editing, live preview, formatting, and incremental parsing. It is the editing showcase; it does not demonstrate export.

This documentation is the export showcase. The article you are reading is Markdown rendered by zmd. Use the links at the end of this page to download that same source as HTML, DOCX, EPUB, LaTeX, Typst, or JSON. The website navigation is added separately and stays out of those exports.

#zmd-block("note", classes: (), attrs: (:))[
This note is rendered by a custom HTML container hook. Its content is ordinary Markdown; the documentation renderer supplies the presentation. #link("https://rishikanthc.com/apps/zmd/customization.html")[See how it works];.
]

#zmd-heading(2, num: "04", attrs: (:))[Syntax and compatibility] <s4>

zmd supports CommonMark and selected GitHub Flavored Markdown extensions, with opt\-in math, wiki links, callouts, frontmatter, footnotes, and structural publishing extensions such as attributes, fenced containers, definition lists, captions, and cross\-references.

The repository reports 652\/652 examples for CommonMark 0.31.2. Extension behavior has deliberate differences, so consult the #link("https://rishikanthc.com/apps/zmd/compatibility.html")[compatibility notes]; before replacing an existing parser.

#zmd-heading(2, num: "05", attrs: (:))[Common questions] <s5>

#zmd-heading(3, num: "5.1", attrs: (:))[Can I use zmd without writing Zig?] <s5-1>

Yes. Use the command\-line tool to convert files, the C API to integrate with other languages, or the Swift bindings for Swift applications. See #link("https://rishikanthc.com/apps/zmd/getting-started.html")[Getting started]; for installation and integration examples.

#zmd-heading(3, num: "5.2", attrs: (:))[Can I customize exported documents?] <s5-2>

Yes. zmd exposes renderer hooks and format\-specific options for controlling output. For example, HTML exports can use custom CSS and named\-container renderers. See #link("https://rishikanthc.com/apps/zmd/customization.html")[Customizing exports]; for the renderer used by this documentation.

#zmd-heading(3, num: "5.3", attrs: (:))[Does zmd export PDF directly?] <s5-3>

No. zmd exports HTML, DOCX, EPUB, LaTeX source, Typst source, and JSON. PDF requires an additional rendering or compilation step outside zmd. See #link("https://rishikanthc.com/apps/zmd/exports.html")[Exporting documents]; for format capabilities and limitations.

#zmd-heading(2, num: "06", attrs: (:))[Project status] <s6>

zmd is an Apache\-2.0 open\-source project maintained by #link("https://rishikanthc.com/")[Rishikanth Chandrasekaran];. It is currently pre\-1.0: pin a release when integrating it, and review changes before upgrading.

The project includes automated tests on Linux and macOS, C API tests, template parity tests, and incremental\-edit fuzz checks. #link("https://github.com/rishikanthc/zmd")[Browse the source]; or #link("https://github.com/rishikanthc/zmd/issues")[report an issue];.
