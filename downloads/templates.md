---
title: "Templates"
author: Rishikanth Chandrasekaran
---

zmd includes a small template language that turns data into Markdown: variables, filters and
logic, interpreted from an AST with no `eval`. It is a port of [knap](https://github.com/obsidianmd/knap).

```
# {{ title | upper }}

{% for tag in tags %}- #{{ tag | kebab }}
{% endfor %}
{{ body | trim }}
```

The port lives in `src/template/` and follows the reference's behaviour (see
[Template compatibility](https://rishikanthc.com/apps/zmd/template-divergences.html) for the few intentional differences) and its
[portable fixtures](https://github.com/rishikanthc/zmd/blob/main/tests/template/render.json).

## Generate and export a document

Download the [template](https://rishikanthc.com/apps/zmd/examples/report.template.md) and its [JSON data](https://rishikanthc.com/apps/zmd/examples/report.json)
into the same directory:

```sh
zmd template validate report.template.md
zmd template render report.template.md --data report.json -o report.md
zmd --to html report.md > report.html
zmd --to docx report.md > report.docx
```

The generated Markdown is:

```markdown
# RELEASE CHECKLIST

- Run tests
- Review exports
- Publish documentation
```

Templates generate text; parsing and exporting are separate steps. This lets
you reuse the same template output in an editor or any of zmd's six exporters.
The documentation build runs the example: inspect the [generated Markdown](https://rishikanthc.com/apps/zmd/examples/report.md)
or [HTML export](https://rishikanthc.com/apps/zmd/examples/report.html).

## Language basics

`{{ value }}` interpolates a variable. Filters transform it from left to right:
`{{ title | trim | upper }}`. `{% for item in items %}` repeats a block, while
`{% if condition %}` selects one:

```text
{% if published %}{{ title | upper }}{% else %}Draft{% endif %}
```

With `title` set to `Release` and `published` set to `true`, this produces
`RELEASE`. Use the offline reference for the full syntax, tags, and available
filters:

```sh
zmd template help syntax
zmd template help tags
zmd template help filters
zmd template help filter upper
```

## CLI

```sh
zmd template render template.md --data article.json -o note.md
zmd template render -t '# {{ title }}' --set title=Hello
zmd template validate template.md
zmd template batch template.md --data articles.csv --output-dir notes
zmd template help filter date   # offline language reference
```

## Zig

```zig
// In build.zig: exe.root_module.addImport("template", dependency.module("template"));
const tmpl = @import("template");

var reg: tmpl.filter.Registry = .empty;
try tmpl.filters.populate(arena, &reg);
const engine: tmpl.engine.Engine = .{ .registry = &reg };

const vars = try tmpl.json.parse(arena, "{\"title\":\"hi\"}");
const r = try engine.render(arena, "# {{ title | upper }}", .{ .variables = vars }, .{});
// r.output, r.errors, r.warnings
```

Everything is allocated from the arena you pass in. Host values missing from the variables can be
supplied through `Input.resolver`. Custom filters go in the registry next to the standard ones
(`reg.put(arena, "name", .{ .func = myFilter })`); a filter with an existing name replaces it.

## C and Swift

`include/zmd_template.h` (`zmd_tpl_*`) is part of the same static library as `zmd.h`; the Swift
wrapper is `TemplateEngine` in `Sources/Zmd/Template.swift`.

```swift
let engine = TemplateEngine()
let result = try engine.render("Hello {{ name }}!", variables: ["name": "Ann"])
result.output      // "Hello Ann!"
result.errors      // [] — template problems are reported, not thrown
```

### Custom filters

Hosts can add filters or replace built-in ones. A filter
receives its input serialised to a string (arrays and objects as JSON) and the raw parameter text,
which keeps string quotes exactly as written (`shout:"?"` → `"?"`). The value before
serialisation and the evaluated arguments are also available, and filters can report warnings.

```swift
let engine = try TemplateEngine(filters: [
    "shout": { call in call.value.uppercased() + "!" },   // String → string result
    "pair":  { _ in ["a", "b"] },                         // other JSON values → typed result
    "kind":  { call in call.rawValue is [Any] ? "array" : "other" },
])
try engine.addFilter("strict") { call in
    guard let n = call.arguments.first as? Int else { throw MyError.missingCount }  // FILTER_ERROR
    call.warn("strict mode")                                                        // FILTER_WARNING
    return String(call.value.prefix(n))
}
```

In C, register a `ZmdTplFilter` callback with `zmd_tpl_engine_add_filter` and return
`ZMD_TPL_FILTER_STRING`, `ZMD_TPL_FILTER_JSON` or `ZMD_TPL_FILTER_ERROR`. Inside the callback,
`zmd_tpl_filter_raw_value`, `zmd_tpl_filter_raw_arguments` and `zmd_tpl_filter_warn` give the value
before serialisation, the evaluated arguments and a way to report warnings. Add filters before sharing an engine
between threads. Parameter validators and `example` metadata are Zig-only.

### Building

The template engine bundles PCRE2 (C), so building it needs libc headers. `-Dtemplates=false`
builds the Markdown-only library. iOS slices use Zig's bundled Darwin headers, or the iOS SDK's with
`-Dios-sysroot=<iOS SDK path>`.

`dist/CZmd.xcframework` is a build output that SwiftPM doesn't rebuild. Rerun
`scripts/make-xcframework.sh` after changing anything under `src/` or `include/`; a stale copy
shows up as missing `ZmdTpl*` types or missing filters in Swift.

## Limits and host responsibilities

Rendering has configurable limits: 1,000,000 bytes of template input,
5,000,000 bytes each for output and values, 100,000 operations, and a nesting
depth of 100 by default. Set them through `Engine.limits` in Zig or
`TemplateLimits` in Swift. Inspect returned errors and warnings before using
partial or failed output.

The interpreter does not evaluate arbitrary JavaScript. Host-provided filters
and resolvers still execute application code, and regex filters have their
own costs. These limits do not impose a wall-clock timeout on host callbacks.
The engine can disable regex behavior with `allow_regex` in Zig or `allowRegex`
in Swift. Generated Markdown is not HTML sanitization; apply the same output
policy you use for any other Markdown source.

## License and provenance

knap is [MIT-licensed](https://github.com/obsidianmd/knap/blob/0160089887642f27579de868ee75eb43fdf40cc8/LICENSE),
Copyright (c) 2026 Obsidian. MIT permits use, modification, redistribution,
sublicensing, and commercial use. Copies or substantial portions must retain
the copyright and permission notice; the software comes without warranty.
This permits the port's inclusion in zmd while retaining its MIT notices.
zmd's own code is Apache-2.0; the port does not become exclusively Apache-2.0.

Verified on 2026-12-25: the upstream license at the linked commit matches
[src/template/LICENSE](https://github.com/rishikanthc/zmd/blob/main/src/template/LICENSE) and
[tests/template/LICENSE](https://github.com/rishikanthc/zmd/blob/main/tests/template/LICENSE) byte for byte.
The repository's [NOTICE](https://github.com/rishikanthc/zmd/blob/main/NOTICE) also includes the attribution and MIT
permission text. Both the v0.3.1 release archive and installed Homebrew package
retain that notice. This verification identifies the license checked, not a
claim that all current upstream features have been ported.

## Testing and parity

`zig build test-template` runs the unit tests and the parity suites against data produced by the
TypeScript reference (kept in `tests/template/`, regenerated by `tools/template-ref/regen.sh`):

| Suite | Compares |
| --- | --- |
| tokenizer, parser | tokens, AST, error positions and messages |
| parameter helpers | 58k checks of the filter-argument parsing |
| render parity | output, errors, warnings for recorded and fuzzed templates |
| portable fixtures | the 188 language-level cases |

`node tools/template-ref/cli-diff.mjs zig-out/bin/zmd` runs 97 CLI scenarios against the reference
CLI and `zmd template`, and compares stdout, stderr, exit status and written files. The reference's
output is renamed first (`knap` becomes `zmd template`).
