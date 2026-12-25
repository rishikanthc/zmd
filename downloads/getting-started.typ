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
#show: zmd-document.with(title: "Getting started", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Getting started], authors: ([Rishikanth Chandrasekaran], ))

Install the command\-line tool, convert a document, then choose the integration that fits your application.

#zmd-heading(2, num: "01", attrs: (:))[Install] <s1>

On macOS or Linux, install from the Homebrew tap:

#zmd-code("sh", "brew install rishikanthc/tap/zmd\nzmd --version")

This installs the #raw("zmd"); executable, #raw("libzmd.a");, and the C headers. Release archives are also available from #link("https://github.com/rishikanthc/zmd/releases")[GitHub Releases];.

#zmd-heading(2, num: "02", attrs: (:))[Convert your first document] <s2>

Create a small Markdown file:

#zmd-code("sh", "printf '# Hello from zmd\\n\\nOne source, many formats.\\n' > hello.md\nzmd hello.md")

Without #raw("--to");, zmd prints an HTML fragment using the GFM parser. With #raw("--to");, it builds a resolved document using the all\-extensions preset and runs an exporter. Syntax flags also apply to exports: use #raw("--to html --commonmark"); for CommonMark syntax, or choose individual extension flags in the library API:

#zmd-code("sh", "zmd --to html hello.md > hello.html\nzmd --to docx hello.md > hello.docx\nzmd --to epub hello.md > hello.epub")

#zmd-block("note", classes: (), attrs: (:))[
DOCX and EPUB output is binary. Redirect it to a file instead of printing it to your terminal.
]

#zmd-heading(2, num: "03", attrs: (:))[Build from source] <s3>

The CI and release workflows use Zig 0.17.1. The package declares a minimum of #raw("0.17.0-dev.2264+230c63650");; use the CI version for a reproducible starting point.

#zmd-code("sh", "git clone https://github.com/rishikanthc/zmd.git\ncd zmd\nzig build\nzig build test")

The build writes the command\-line tool to #raw("zig-out/bin/zmd");, the library to #raw("zig-out/lib/");, and headers to #raw("zig-out/include/");.

#raw("zig build -Dtemplates=false"); excludes the template engine and PCRE2 from the static library. The command\-line tool still includes its template command.

#zmd-heading(2, num: "04", attrs: (:))[Use from Zig] <s4>

Add the package, then import its public module in your build:

#zmd-code("sh", "zig fetch --save git+https://github.com/rishikanthc/zmd")

#zmd-code("zig", "const zmd = b.dependency(\"zmd\", .{\n    .target = target,\n    .optimize = optimize,\n});\nexe.root_module.addImport(\"zmd\", zmd.module(\"zmd\"));")

For an application release, pin the dependency to a specific tag or commit rather than following the default branch.

#zmd-heading(2, num: "05", attrs: (:))[Use from C] <s5>

Include #raw("zmd.h"); and link #raw("libzmd.a"); with your application's C runtime. A minimal document lifecycle looks like this:

#zmd-code("c", "ZmdDoc *doc = zmd_doc_new(ZMD_OPT_GFM);\nif (!doc) return;\nif (zmd_doc_set_text(doc, text, len) == ZMD_OK) {\n    char *html = zmd_doc_render_html(doc, NULL);\n    if (html) zmd_free(html);\n}\nzmd_doc_free(doc);")

The header documents the available types and functions. Keep ownership explicit: free rendered strings with #raw("zmd_free"); and documents with #raw("zmd_doc_free");.

#zmd-heading(2, num: "06", attrs: (:))[Use from Swift] <s6>

The Swift wrapper currently references a locally built XCFramework. Build it before running the package:

#zmd-code("sh", "scripts/make-xcframework.sh\nswift build\nswift test")

See the #link("https://github.com/rishikanthc/zmd/tree/main/Sources/Zmd")[Swift examples in the repository]; for editing, resolved documents, templates, and canvases. A prebuilt Swift package distribution is not currently part of the installation flow.

#zmd-heading(2, num: "07", attrs: (:))[Explore the other workflows] <s7>

#link("https://rishikanthc.com/apps/zmd/canvas.html")[Markdown canvases]; store card content and layout in a single Markdown file, with conversion to and from JSON Canvas. #link("https://rishikanthc.com/apps/zmd/templates.html")[Templates]; generate Markdown from data before parsing, editing, or exporting it. Both guides include downloadable inputs and examples you can run with the CLI.
