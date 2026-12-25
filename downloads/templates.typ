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
#show: zmd-document.with(title: "Templates", author: ("Rishikanth Chandrasekaran", ))
#zmd-title(title: [Templates], authors: ([Rishikanth Chandrasekaran], ))

zmd includes a small template language that turns data into Markdown: variables, filters and logic, interpreted from an AST with no #raw("eval");. It is a port of #link("https://github.com/obsidianmd/knap")[knap];.

#zmd-code(none, "# {{ title | upper }}\n\n{% for tag in tags %}- #{{ tag | kebab }}\n{% endfor %}\n{{ body | trim }}")

The port lives in #raw("src/template/"); and follows the reference's behaviour (see #link("https://rishikanthc.com/apps/zmd/template-divergences.html")[Template compatibility]; for the few intentional differences) and its #link("https://github.com/rishikanthc/zmd/blob/main/tests/template/render.json")[portable fixtures];.

#zmd-heading(2, num: "01", attrs: (:))[Generate and export a document] <s1>

Download the #link("https://rishikanthc.com/apps/zmd/examples/report.template.md")[template]; and its #link("https://rishikanthc.com/apps/zmd/examples/report.json")[JSON data]; into the same directory:

#zmd-code("sh", "zmd template validate report.template.md\nzmd template render report.template.md --data report.json -o report.md\nzmd --to html report.md > report.html\nzmd --to docx report.md > report.docx")

The generated Markdown is:

#zmd-code("markdown", "# RELEASE CHECKLIST\n\n- Run tests\n- Review exports\n- Publish documentation")

Templates generate text; parsing and exporting are separate steps. This lets you reuse the same template output in an editor or any of zmd's six exporters. The documentation build runs the example: inspect the #link("https://rishikanthc.com/apps/zmd/examples/report.md")[generated Markdown]; or #link("https://rishikanthc.com/apps/zmd/examples/report.html")[HTML export];.

#zmd-heading(2, num: "02", attrs: (:))[Language basics] <s2>

#raw("{{ value }}"); interpolates a variable. Filters transform it from left to right: #raw("{{ title | trim | upper }}");. #raw("{% for item in items %}"); repeats a block, while #raw("{% if condition %}"); selects one:

#zmd-code("text", "{% if published %}{{ title | upper }}{% else %}Draft{% endif %}")

With #raw("title"); set to #raw("Release"); and #raw("published"); set to #raw("true");, this produces #raw("RELEASE");. Use the offline reference for the full syntax, tags, and available filters:

#zmd-code("sh", "zmd template help syntax\nzmd template help tags\nzmd template help filters\nzmd template help filter upper")

#zmd-heading(2, num: "03", attrs: (:))[CLI] <s3>

#zmd-code("sh", "zmd template render template.md --data article.json -o note.md\nzmd template render -t '# {{ title }}' --set title=Hello\nzmd template validate template.md\nzmd template batch template.md --data articles.csv --output-dir notes\nzmd template help filter date   # offline language reference")

#zmd-heading(2, num: "04", attrs: (:))[Zig] <s4>

#zmd-code("zig", "// In build.zig: exe.root_module.addImport(\"template\", dependency.module(\"template\"));\nconst tmpl = @import(\"template\");\n\nvar reg: tmpl.filter.Registry = .empty;\ntry tmpl.filters.populate(arena, &reg);\nconst engine: tmpl.engine.Engine = .{ .registry = &reg };\n\nconst vars = try tmpl.json.parse(arena, \"{\\\"title\\\":\\\"hi\\\"}\");\nconst r = try engine.render(arena, \"# {{ title | upper }}\", .{ .variables = vars }, .{});\n// r.output, r.errors, r.warnings")

Everything is allocated from the arena you pass in. Host values missing from the variables can be supplied through #raw("Input.resolver");. Custom filters go in the registry next to the standard ones (#raw("reg.put(arena, \"name\", .{ .func = myFilter })");); a filter with an existing name replaces it.

#zmd-heading(2, num: "05", attrs: (:))[C and Swift] <s5>

#raw("include/zmd_template.h"); (#raw("zmd_tpl_*");) is part of the same static library as #raw("zmd.h");; the Swift wrapper is #raw("TemplateEngine"); in #raw("Sources/Zmd/Template.swift");.

#zmd-code("swift", "let engine = TemplateEngine()\nlet result = try engine.render(\"Hello {{ name }}!\", variables: [\"name\": \"Ann\"])\nresult.output      // \"Hello Ann!\"\nresult.errors      // [] — template problems are reported, not thrown")

#zmd-heading(3, num: "5.1", attrs: (:))[Custom filters] <s5-1>

Hosts can add filters or replace built\-in ones. A filter receives its input serialised to a string (arrays and objects as JSON) and the raw parameter text, which keeps string quotes exactly as written (#raw("shout:\"?\""); → #raw("\"?\"");). The value before serialisation and the evaluated arguments are also available, and filters can report warnings.

#zmd-code("swift", "let engine = try TemplateEngine(filters: [\n    \"shout\": { call in call.value.uppercased() + \"!\" },   // String → string result\n    \"pair\":  { _ in [\"a\", \"b\"] },                         // other JSON values → typed result\n    \"kind\":  { call in call.rawValue is [Any] ? \"array\" : \"other\" },\n])\ntry engine.addFilter(\"strict\") { call in\n    guard let n = call.arguments.first as? Int else { throw MyError.missingCount }  // FILTER_ERROR\n    call.warn(\"strict mode\")                                                        // FILTER_WARNING\n    return String(call.value.prefix(n))\n}")

In C, register a #raw("ZmdTplFilter"); callback with #raw("zmd_tpl_engine_add_filter"); and return #raw("ZMD_TPL_FILTER_STRING");, #raw("ZMD_TPL_FILTER_JSON"); or #raw("ZMD_TPL_FILTER_ERROR");. Inside the callback, #raw("zmd_tpl_filter_raw_value");, #raw("zmd_tpl_filter_raw_arguments"); and #raw("zmd_tpl_filter_warn"); give the value before serialisation, the evaluated arguments and a way to report warnings. Add filters before sharing an engine between threads. Parameter validators and #raw("example"); metadata are Zig\-only.

#zmd-heading(3, num: "5.2", attrs: (:))[Building] <s5-2>

The template engine bundles PCRE2 (C), so building it needs libc headers. #raw("-Dtemplates=false"); builds the Markdown\-only library. iOS slices use Zig's bundled Darwin headers, or the iOS SDK's with #raw("-Dios-sysroot=<iOS SDK path>");.

#raw("dist/CZmd.xcframework"); is a build output that SwiftPM doesn't rebuild. Rerun #raw("scripts/make-xcframework.sh"); after changing anything under #raw("src/"); or #raw("include/");; a stale copy shows up as missing #raw("ZmdTpl*"); types or missing filters in Swift.

#zmd-heading(2, num: "06", attrs: (:))[Limits and host responsibilities] <s6>

Rendering has configurable limits: 1,000,000 bytes of template input, 5,000,000 bytes each for output and values, 100,000 operations, and a nesting depth of 100 by default. Set them through #raw("Engine.limits"); in Zig or #raw("TemplateLimits"); in Swift. Inspect returned errors and warnings before using partial or failed output.

The interpreter does not evaluate arbitrary JavaScript. Host\-provided filters and resolvers still execute application code, and regex filters have their own costs. These limits do not impose a wall\-clock timeout on host callbacks. The engine can disable regex behavior with #raw("allow_regex"); in Zig or #raw("allowRegex"); in Swift. Generated Markdown is not HTML sanitization; apply the same output policy you use for any other Markdown source.

#zmd-heading(2, num: "07", attrs: (:))[License and provenance] <s7>

knap is #link("https://github.com/obsidianmd/knap/blob/0160089887642f27579de868ee75eb43fdf40cc8/LICENSE")[MIT\-licensed];, Copyright (c) 2026 Obsidian. MIT permits use, modification, redistribution, sublicensing, and commercial use. Copies or substantial portions must retain the copyright and permission notice; the software comes without warranty. This permits the port's inclusion in zmd while retaining its MIT notices. zmd's own code is Apache\-2.0; the port does not become exclusively Apache\-2.0.

Verified on 2026\-12\-25: the upstream license at the linked commit matches #link("https://github.com/rishikanthc/zmd/blob/main/src/template/LICENSE")[src\/template\/LICENSE]; and #link("https://github.com/rishikanthc/zmd/blob/main/tests/template/LICENSE")[tests\/template\/LICENSE]; byte for byte. The repository's #link("https://github.com/rishikanthc/zmd/blob/main/NOTICE")[NOTICE]; also includes the attribution and MIT permission text. Both the v0.3.1 release archive and installed Homebrew package retain that notice. This verification identifies the license checked, not a claim that all current upstream features have been ported.

#zmd-heading(2, num: "08", attrs: (:))[Testing and parity] <s8>

#raw("zig build test-template"); runs the unit tests and the parity suites against data produced by the TypeScript reference (kept in #raw("tests/template/");, regenerated by #raw("tools/template-ref/regen.sh");):

#zmd-table(columns: 2, classes: (), attrs: (:), table(
  columns: 2,
  align: (left, left, ),
  table.header([Suite], [Compares], ),
  [tokenizer, parser], [tokens, AST, error positions and messages], 
  [parameter helpers], [58k checks of the filter\-argument parsing], 
  [render parity], [output, errors, warnings for recorded and fuzzed templates], 
  [portable fixtures], [the 188 language\-level cases], 
))

#raw("node tools/template-ref/cli-diff.mjs zig-out/bin/zmd"); runs 97 CLI scenarios against the reference CLI and #raw("zmd template");, and compares stdout, stderr, exit status and written files. The reference's output is renamed first (#raw("knap"); becomes #raw("zmd template");).
