---
title: "A Markdown engine for developers"
author: Rishikanth Chandrasekaran
---

zmd parses Markdown into a source-mapped syntax tree, updates documents as you edit, and exports resolved content to six formats. It is written in Zig, with C and Swift bindings for application developers.

## What can I build with zmd?

Use the parser when you need to understand a document. Use a live document when you need to edit it. Use the resolved document and exporters when you need to publish it.

| Layer | What it gives you |
| --- | --- |
| Parser | A flat AST, content ranges, and markup ranges in UTF-8 bytes |
| Live document | Incremental edits and a report of the affected range |
| Resolved document | Shared numbering, cross-references, citations, and table structure |
| Canvases | JSON Canvas layout with Markdown card content and live editing |
| Templates | Data-driven Markdown generation with variables, filters, and logic |
| Exporters | HTML, LaTeX, Typst, JSON, EPUB, and DOCX |

The layers can be used independently. A text editor does not need to use the export pipeline, and an export tool does not need to keep a live document.

## Start with your use case

- **Build an editor.** Read [Parsing and editing](https://rishikanthc.com/apps/zmd/parsing.html) for source ranges and incremental updates.
- **Build a canvas editor.** Read [Markdown canvases](https://rishikanthc.com/apps/zmd/canvas.html) for layout, conversion, and card editing.
- **Generate Markdown from data.** Read [Templates](https://rishikanthc.com/apps/zmd/templates.html) for the language, custom filters, and export pipeline.
- **Publish a document.** Read [Exporting documents](https://rishikanthc.com/apps/zmd/exports.html) for the six formats and their trade-offs.
- **Control the output.** Read [Customizing exports](https://rishikanthc.com/apps/zmd/customization.html) for renderer hooks and styling.
- **Try the command line.** Follow [Getting started](https://rishikanthc.com/apps/zmd/getting-started.html) to install and convert your first file.

## See it in use

[mdpad](https://mdpad.ink/) is a working application demonstrating live editing, live preview, formatting, and incremental parsing. It is the editing showcase; it does not demonstrate export.

This documentation is the export showcase. The article you are reading is Markdown rendered by zmd. Use the links at the end of this page to download that same source as HTML, DOCX, EPUB, LaTeX, Typst, or JSON. The website navigation is added separately and stays out of those exports.

::: note
This note is rendered by a custom HTML container hook. Its content is ordinary Markdown; the documentation renderer supplies the presentation. [See how it works](https://rishikanthc.com/apps/zmd/customization.html).
:::

## Syntax and compatibility

zmd supports CommonMark and selected GitHub Flavored Markdown extensions, with opt-in math, wiki links, callouts, frontmatter, footnotes, and structural publishing extensions such as attributes, fenced containers, definition lists, captions, and cross-references.

The repository reports 652/652 examples for CommonMark 0.31.2. Extension behavior has deliberate differences, so consult the [compatibility notes](https://rishikanthc.com/apps/zmd/compatibility.html) before replacing an existing parser.

## Common questions

### Can I use zmd without writing Zig?

Yes. Use the command-line tool to convert files, the C API to integrate with other
languages, or the Swift bindings for Swift applications. See [Getting started](https://rishikanthc.com/apps/zmd/getting-started.html)
for installation and integration examples.

### Can I customize exported documents?

Yes. zmd exposes renderer hooks and format-specific options for controlling output.
For example, HTML exports can use custom CSS and named-container renderers. See
[Customizing exports](https://rishikanthc.com/apps/zmd/customization.html) for the renderer used by this documentation.

### Does zmd export PDF directly?

No. zmd exports HTML, DOCX, EPUB, LaTeX source, Typst source, and JSON. PDF requires
an additional rendering or compilation step outside zmd. See [Exporting documents](https://rishikanthc.com/apps/zmd/exports.html)
for format capabilities and limitations.

## Project status

zmd is an Apache-2.0 open-source project maintained by [Rishikanth Chandrasekaran](https://rishikanthc.com/). It is currently pre-1.0: pin a release when integrating it, and review changes before upgrading.

The project includes automated tests on Linux and macOS, C API tests, template parity tests, and incremental-edit fuzz checks. [Browse the source](https://github.com/rishikanthc/zmd) or [report an issue](https://github.com/rishikanthc/zmd/issues).
