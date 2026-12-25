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
#show: zmd-document.with(title: "Intentional divergences from knap (TypeScript)", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Intentional divergences from knap (TypeScript)], authors: ([Rishikanth Chandrasekaran], ))

The port targets knap's #emph[language behaviour]; (the portable fixtures in #raw("tests/template/render.json"); and the recorded corpus), not JavaScript engine quirks. Each entry says what differs and why.

#zmd-table(columns: 4, classes: (), attrs: (:), table(
  columns: (26.0fr, 20.6fr, 27.4fr, 27.0fr, ),
  align: (left, left, left, left, ),
  table.header([Area], [knap (JS)], [zmd (Zig)], [Why], ),
  [String length \/ slicing \/ truncation], [UTF\-16 code units], [Unicode code points], [Natural for UTF\-8 strings; avoids splitting surrogate pairs], 
  [Render limits (#raw("maxOutputLength");, #raw("maxValueLength");)], [UTF\-16 length], [byte length], [Cheap and deterministic], 
  [Lowercasing for #raw("contains");, similarity hints], [Unicode #raw("toLowerCase");], [ASCII case folding], [No Unicode case tables in Zig std], 
  [Dates], [dayjs, host timezone and locale], [UTC, English names], [Deterministic output], 
  [Regex], [JavaScript #raw("RegExp");], [vendored PCRE2, JS patterns translated (#raw("text_regex.zig");)], [No regex in Zig std], 
  [Async filters and resolvers], [#raw("Promise");\-based], [synchronous callbacks], [Zig has no event loop requirement here], 
  [Object\/array #raw("==");], [JavaScript reference equality], [same (identity), but distinct empty arrays may compare equal], [Allocation detail], 
  [Variables passed to #raw("render");], [mutated by #raw("{% set %}");], [copied first], [Caller data stays untouched], 
))

#zmd-heading(2, num: "01", attrs: (:))[Filter\-level notes (from the port)] <s1>

#zmd-table(columns: 3, classes: (), attrs: (:), table(
  columns: (22.5fr, 33.8fr, 33.8fr, ),
  align: (left, left, left, ),
  table.header([Filter(s)], [Difference], [Why], ),
  [#raw("length");, #raw("slice"); (string), #raw("reverse"); (string)], [Count\/reverse by Unicode code point. The reference turns an emoji into lone surrogates when reversing.], [Strings are UTF\-8; code points are the natural unit], 
  [#raw("map");], [A string\-literal expression such as #raw("x => \"<${x}>\""); inserts the item literally; the reference runs it through JS #raw("String.replace");, so #raw("$&");\/#raw("$$"); inside an item would be interpreted], [JS replacement\-pattern quirk], 
  [#raw("footnote");], [Footnote ids lowercase ASCII only], [No Unicode case tables in Zig std], 
  [#raw("fragment_link");], [Uses a local PCRE2\-based #raw("strip_md");: #raw("\\w"); is ASCII, #raw("\\s"); is PCRE's Unicode whitespace, #raw(".");\/#raw("^");\/#raw("$"); use #raw("\\r");\/#raw("\\n"); only as line ends], [Regex dialect], 
  [#raw("hard_break");], [Only #raw("\\r"); and #raw("\\n"); start a line (not U\+2028\/U\+2029)], [Regex dialect], 
  [#raw("table");], [Inputs that make the reference throw a JS exception (null rows, non\-array rows after an array first row) emit the "Could not parse value as JSON table data" warning and return the input unchanged], [Reconstructed from the source; no reference test or fuzz case exercises it], 
  [#raw("link");], [On an array of objects each object's entries are joined with #raw(",");, as in the reference], [Kept for parity], 
  [Regex\-taking filters], [PCRE2 syntax (a superset of JavaScript's for common patterns); no #raw("lastIndex"); state], [Vendored engine], 
  [#raw("replace");, #raw("split");], [Regexes are translated from JavaScript to PCRE2 (#raw("text_regex.zig");: ASCII #raw("\\w \\d \\s \\b");, JS line terminators). An astral character is one code point, so empty matches and #raw("split('')"); never fall inside a surrogate pair], [Code\-point strings], 
  [#raw("safe_name");], [The 245\-character cut counts code points], [Code\-point strings], 
  [#raw("truncate");], [Approximate grapheme segmentation (combining marks, ZWJ emoji, flags, Hangul, variation selectors) instead of #raw("Intl.Segmenter");], [No ICU in Zig std], 
  [#raw("upper");, #raw("lower");, #raw("capitalize");, #raw("title");], [Case tables for ASCII, Latin\-1\/Extended, Greek, Cyrillic, Armenian (plus ß→SS, ligatures, final sigma); other scripts unchanged], [No Unicode tables in Zig std], 
  [Regex error messages], [V8 wording for common mistakes (#raw("Unterminated group");, #raw("Nothing to repeat");, …); rarer errors use PCRE2's text], [Different engine], 
  [#raw("date");], [UTC and English only. Formats lacking year\/day fill from the real current UTC date, as dayjs does. Tokens #raw("z");, #raw("zzz");, #raw("gggg"); fail with #raw("unsupported date format token"); (the reference throws a minifier\-dependent TypeError because those dayjs plugins are not loaded)], [Deterministic output], 
  [#raw("calc");, #raw("number_format");], [#raw("pow"); via libc; #raw("toFixed"); is exact big\-integer arithmetic (#raw("1.005"); → #raw("1.00");)], [Matches V8], 
))
