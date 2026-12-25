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
#show: zmd-document.with(title: "Compatibility and limits", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Compatibility and limits], authors: ([Rishikanth Chandrasekaran], ))

Choose the dialect your application requires, and test representative documents before switching parsers. Markdown extensions are not uniformly implemented across engines.

#zmd-heading(2, num: "01", attrs: (:))[CommonMark] <s1>

The repository's published conformance result is 652\/652 examples for CommonMark 0.31.2. This is a reported result, not a promise that every extension behaves identically to another engine.

#zmd-heading(2, num: "02", attrs: (:))[Extension differences] <s2>

The README records these deliberate differences from the md4c extension fixtures:

#list(tight: true,
  [Table pipes inside code spans follow zmd's GitHub\-oriented behavior.],
  [Bare\-link boundaries differ in some permissive\-autolink cases.],
  [A #raw("$$"); line is treated as a display math block.],
  [Wiki\-link labels are not parsed for inline formatting.],
)

Use the #link("https://github.com/rishikanthc/zmd#benchmarks")[README conformance table]; for the reported per\-suite counts and benchmark methodology.

#zmd-heading(2, num: "03", attrs: (:))[Integration limits] <s3>

#list(tight: true,
  [Offsets are UTF\-8 bytes. Convert them explicitly for UTF\-16 APIs.],
  [Link titles are recovered from source rather than stored directly in the AST.],
  [Reference\-label case folding covers Latin, Greek, and Cyrillic.],
  [Some edits require a full parse; nested containers limit incremental scope.],
  [The Swift package requires a local XCFramework build. The iOS slices have build checks but are not described as tested in a shipping iOS app.],
)

#zmd-heading(2, num: "04", attrs: (:))[Export limits] <s4>

Not every Markdown construct has an equivalent in every format. Exporters return warnings for limitations; applications should inspect them. Math may require a rendering callback or an external compilation toolchain. HTML\-specific widgets do not become interactive in DOCX or EPUB.

This website's downloads demonstrate the generated files, but do not certify identical layout across every word processor or e\-reader.

#zmd-heading(2, num: "05", attrs: (:))[Security and untrusted input] <s5>

Parser correctness and output safety are separate concerns. Decide whether your application permits raw HTML, external resources, custom URL schemes, or executable widgets. Apply sanitization and resource restrictions where the application needs them.

#zmd-heading(2, num: "06", attrs: (:))[Report a problem] <s6>

#link("https://github.com/rishikanthc/zmd/issues")[Open an issue]; with a minimal Markdown input, the dialect and version, the expected result, and the actual output. For incremental\-edit problems, include the original text and edit offsets as well.
