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
#show: zmd-document.with(title: "Exporters", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Exporters], authors: ([Rishikanth Chandrasekaran], ))

An exporter turns a resolved document (#raw("zmd.Doc");) into one output format. zmd has six: #raw("html");, #raw("latex");, #raw("typst");, #raw("json");, #raw("epub"); and #raw("docx");. This page is the contract they share, and a guide to extending them or adding a new one.

#zmd-heading(2, num: "01", attrs: (:))[The contract] <s1>

#zmd-code("zig", "pub fn render(arena: Allocator, d: *const Doc, opts: Options) !core.Output\n// Output = { bytes, warnings }   (the document's warnings first, then the export's)")

#list(tight: true,
  [#strong[Pure.]; No I\/O. Anything that needs the world (KaTeX, image sizes, a site's URL layout) comes in through #raw("Options"); as a callback: #raw("core.UrlResolver"); or #raw("core.MathRenderer");.],
  [#strong[Read the #raw("Doc");; don't re\-derive it.]; Numbers, ids, labels, captions, notes, citations and table grids are resolved once, in #raw("doc/");. An exporter that numbers sections itself will disagree with the others. #raw("d.info[i]"); sits beside #raw("d.nodes[i]");.],
  [#strong[Vanilla.]; Map each construct to the plainest form that means it in the format. Leave the look to a style layer.],
  [#strong[Every construct has a rendering.]; An unknown #raw("::: name"); container gets the format's generic container (#raw("<div class=\"name\">");, #raw("zmdblock{name}");). Something the format can't carry (raw HTML in LaTeX, an SVG image in LaTeX) becomes a warning, never a silent drop.],
  [#strong[Raw blocks:]; a #raw("```{=format}"); block is passed through by the exporter of that format and left out by the others (Pandoc's convention).],
)

#zmd-heading(2, num: "02", attrs: (:))[Writers and extensions] <s2>

Each format has a #raw("Writer"); with two entry points per node class:

#zmd-table(columns: 2, classes: (), attrs: (:), table(
  columns: 2,
  align: (left, left, ),
  table.header([call], [does], ),
  [#raw("w.block(i)");], [offers block #raw("i"); to the extensions, else #raw("w.defaultBlock(i)");], 
  [#raw("w.inlineNode(i)");], [the same for an inline], 
  [#raw("w.blocks(i)"); \/ #raw("w.inlines(i)");], [the children of #raw("i");, each through #raw("block");\/#raw("inlineNode");], 
  [#raw("w.defaultBlock(i)");], [the vanilla rendering, #emph[without]; consulting extensions], 
  [#raw("w.document()");], [an extension's frame, else the vanilla one (#raw("standalone");)], 
))

An #raw("Extension"); (#raw("core.Extension(Writer)");) sets only the hooks it needs:

#zmd-code("zig", ".{\n    .ctx = &state,                                  // passed back to every hook\n    .containers = &.{ .{ .name = \"card\", .render = card } },\n    .block = block,       // fn (ctx, w, i) !bool : true = handled\n    .@\"inline\" = inl,     // fn (ctx, w, i) !bool\n    .document = frame,    // fn (ctx, w) !bool    : the page / preamble\n}")

Extensions are consulted in order, and the first that handles a node wins. Within one extension, a matching container comes before #raw("block");. Three patterns cover almost everything:

#list(tight: true,
  [#strong[Replace:]; render the node yourself and return #raw("true");.],
  [#strong[Wrap:]; write something, call #raw("w.defaultBlock(i)");, write something, and return #raw("true");.],
  [#strong[Decline:]; return #raw("false"); for nodes you don't style.],
)

Never call #raw("w.block(i)"); on the node you're handling. That re\-enters your own hook. Call #raw("w.defaultBlock(i)"); for the node and #raw("w.blocks(i)"); for its children.

#zmd-heading(2, num: "03", attrs: (:))[Styling LaTeX] <s3>

The LaTeX exporter writes hook macros where the HTML exporter writes a class. A style is a #raw(".sty"); that defines them:

#zmd-table(columns: 3, classes: (), attrs: (:), table(
  columns: (21.0fr, 51.6fr, 48.9fr, ),
  align: (left, left, left, ),
  table.header([Markdown], [LaTeX], [style it with], ),
  [#raw("::: name {title=T}");], [#raw("\\begin{zmdblock}{name}[T] … \\end{zmdblock}");], [#raw("\\zmdDefineBlock{name}{begin}{end}");], 
  [#raw("[text]{.cls}");], [#raw("\\zmdspan{cls}{text}");], [#raw("\\zmdDefineSpan{cls}{… #1 …}");], 
  [#raw("> [!TIP] Title");], [#raw("\\begin{zmdblock}{callout-tip}[Title]");], [#raw("\\zmdDefineBlock{callout-tip}{…}{…}");], 
))

Inside a block's begin code, #raw("\\zmdtitle"); is its title. An undefined block is just its content, and an undefined span is just its text, so a document always compiles and a style only adds.

Tight lists open with #raw("\\tightlist"); (as in Pandoc), so a style decides what "tight" means. Images go through #raw("\\zmdgraphic");, which scales them down to the line width and to 70% of the page height.

#strong[Raw blocks for other formats]; (#raw("```{=svg}");, HTML blocks) go to #raw("Options.raw");, a #raw("core.RawConverter");. It may turn a block into a file to include (an SVG diagram rendered to PDF, say) or return null to leave it out, with a warning. Without a converter, the block is left out with a warning; nothing is dropped silently.

Numbered headings, figures and tables get #raw("\\zmdnum{counter}{number}"); right before them. That sets #raw("\\the<counter>"); to the resolved number, so the PDF shows the same "01", "2.1" and "A1" as the HTML. Cross\-references print the document's label text ("Section 01").

#zmd-heading(2, num: "04", attrs: (:))[Interactive widgets (HTML)] <s4>

A #raw("::: widget"); runs in the HTML export; every other format shows its fallback (the blocks in it that aren't its code, style or data), or nothing.

#zmd-code("markdown", "---\nwidgets: [widgets/kit.js, widgets/kit.css]   # page scripts/styles (classic; may register widgets by name)\nassets: [data/, img/logo.png]                # files widgets read; a directory: its files\n---\n\n::: widget {#rate height=150}                # inline: code, style and data in the Markdown\n```js\nexport default function (root, { data, ui }) { … }\n```\n```css\n#rate input { width: 100% }\n```\n```yaml\nstart: 40\n```\nFallback: shown in print, e-readers, and until the widget mounts.\n:::\n\n::: widget {src=widgets/bars.js assets=\"data/reads.json\"}   # a widget file\n:::\n\n::: widget {name=clock}                       # registered by a page script: zmd.widget(\"clock\", mount)\n:::")

Code is written as a module and runs as a classic script (no bundler, and a page opened from disk works): #raw("export default"); becomes the mount function; without it the code is the function's body (#raw("root");, #raw("ctx"); in scope); #raw("export"); on helpers is dropped; #raw("import"); isn't supported. The mount function gets #raw("(root, ctx)");, #raw("ctx = { id, name, data, ui, asset(path), json(path), text(path) }");. #raw("```{=js}"); \/ #raw("```{=css}"); blocks anywhere add page code and style. Scripts written against the older #raw("docma.widget"); \/ #raw("docma.widgets"); globals run unchanged. Once mounted, a widget whose content is wider than its box is marked #raw("data-overflow");, with the width it needs in #raw("--widget-need");, for a style to let it break out (#raw(".column"); opts out; #raw("zmd.fit(root)"); measures again).

#raw("html.Options.widgets"); decides where files come from and go: #raw("files"); (a #raw("core.FileReader");) and #raw("list"); read them; with #raw("out"); (a #raw("widgets.Sink");) scripts, styles and assets are written beside the page and linked, else everything is inline (assets as data URLs) in one file. #raw("enabled = false"); writes fallbacks only (EPUB does). A flavor that writes its own frame calls #raw("w.widgetScripts()"); before #raw("</body>");.

#zmd-heading(2, num: "05", attrs: (:))[Adding a format] <s5>

#enum(tight: true,
  [#raw("src/exporters/<format>.zig"); with #raw("Options");, #raw("Writer");, #raw("Extension = core.Extension(Writer)"); and #raw("render");. Copy the dispatch section of #raw("latex.zig");. It's about 30 lines and identical across formats.],
  [#raw("defaultBlock"); and #raw("defaultInline");: a #raw("switch"); over #raw("node.Kind");. Start from #raw("latex.zig");, since it's the smallest complete one.],
  [Export it from #raw("root.zig"); (#raw("exporters.<format>");) and add it to #raw("zmd --to"); in #raw("cli.zig");.],
  [Add tests at the bottom of the file: one for the whole dialect, one for an extension. Then compile real output from a document that uses every construct (#raw("zmd --to <format> FILE");).],
)
