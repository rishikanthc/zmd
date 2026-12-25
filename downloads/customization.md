---
title: "Customizing exports"
author: Rishikanth Chandrasekaran
---

Keep Markdown as the source of truth while giving each output an appropriate presentation. zmd exporters expose hooks for named containers, blocks, inline nodes, and the document frame.

## A real example from this site

The note below is not hardcoded into the page template. It starts as a named container in Markdown:

```markdown
::: note
One source, with a presentation chosen by the exporter.
:::
```

::: note
One source, with a presentation chosen by the exporter.
:::

The documentation renderer registers a handler for the container name `note`:

```zig
fn note(_: ?*anyopaque, w: *html.Writer, i: u32) anyerror!void {
    try w.raw("<aside class=\"doc-note\" aria-label=\"Note\">");
    try w.blocks(i);
    try w.raw("</aside>\n");
}

const extension: html.Extension = .{
    .containers = &.{.{ .name = "note", .render = note }},
};
const output = try html.render(arena, &doc, .{
    .extensions = &.{extension},
    .highlight = true,
});
```

The shipped renderer also adds the small “Note” label. [Read the complete renderer](https://github.com/rishikanthc/zmd/blob/main/docs/site/render.zig) to see the working implementation compiled for every documentation build.

The download exports intentionally use the default exporters. Compare this styled note with the standalone HTML download to see the difference between shared content and a custom rendering layer.

## Choose a hook

| Hook | Typical use |
| --- | --- |
| Named container | Render a `::: note`, card, or domain-specific block |
| Block | Replace or wrap a heading, code block, or other block |
| Inline | Customize an inline construct |
| Document | Supply a document frame or preamble |

Extensions run in order. The first handler that accepts a node wins. Block and inline hooks return `true` when handled and `false` to let the default rendering proceed.

## Wrap the default safely

Call `w.defaultBlock(i)` to reuse the default renderer for the current node. Call `w.blocks(i)` to render its children through the extension machinery.

Do not call `w.block(i)` from the handler for that same node: it re-enters the hook and can recurse indefinitely.

## Style each format appropriately

For HTML, use a stylesheet and semantic elements. The HTML exporter can also emit syntax-highlighting tokens with `highlight = true`.

For LaTeX, the exporter emits hook macros such as `zmdblock` and `zmdspan`; a style package can define their appearance. Other formats have their own options and writer types. An HTML extension is not automatically a DOCX or EPUB theme.

The [Exporter API](https://rishikanthc.com/apps/zmd/exporter-api.html) documents the shared extension contract, LaTeX hooks, resource callbacks, and the steps for adding a new format.

## Rebuild these docs

From a checkout with Zig 0.17.1 and Python 3:

```sh
zig build docs-render -Doptimize=ReleaseFast
zig build -Doptimize=ReleaseFast
python3 scripts/build-docs.py
python3 -m http.server 8080 --directory dist/docs
```

Open `http://localhost:8080`. The build compiles this site's custom HTML renderer and generates all six downloads from each page's Markdown. Python assembles the navigation and writes files; zmd does the Markdown parsing and document export.
