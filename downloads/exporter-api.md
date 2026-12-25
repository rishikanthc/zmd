---
title: "Exporters"
author: Rishikanth Chandrasekaran
---

An exporter turns a resolved document (`zmd.Doc`) into one output format.
zmd has six: `html`, `latex`, `typst`, `json`, `epub` and `docx`. This page
is the contract they share, and a guide to extending them or adding a new one.

## The contract

```zig
pub fn render(arena: Allocator, d: *const Doc, opts: Options) !core.Output
// Output = { bytes, warnings }   (the document's warnings first, then the export's)
```

- **Pure.** No I/O. Anything that needs the world (KaTeX, image sizes, a
  site's URL layout) comes in through `Options` as a callback:
  `core.UrlResolver` or `core.MathRenderer`.
- **Read the `Doc`; don't re-derive it.** Numbers, ids, labels, captions,
  notes, citations and table grids are resolved once, in `doc/`. An exporter
  that numbers sections itself will disagree with the others. `d.info[i]`
  sits beside `d.nodes[i]`.
- **Vanilla.** Map each construct to the plainest form that means it in the
  format. Leave the look to a style layer.
- **Every construct has a rendering.** An unknown `::: name` container gets
  the format's generic container (`<div class="name">`, `zmdblock{name}`).
  Something the format can't carry (raw HTML in LaTeX, an SVG image in
  LaTeX) becomes a warning, never a silent drop.
- **Raw blocks:** a ```` ```{=format} ```` block is passed through by the
  exporter of that format and left out by the others (Pandoc's convention).

## Writers and extensions

Each format has a `Writer` with two entry points per node class:

| call                 | does                                                          |
|----------------------|---------------------------------------------------------------|
| `w.block(i)`         | offers block `i` to the extensions, else `w.defaultBlock(i)`  |
| `w.inlineNode(i)`    | the same for an inline                                        |
| `w.blocks(i)` / `w.inlines(i)` | the children of `i`, each through `block`/`inlineNode` |
| `w.defaultBlock(i)`  | the vanilla rendering, *without* consulting extensions        |
| `w.document()`       | an extension's frame, else the vanilla one (`standalone`)     |

An `Extension` (`core.Extension(Writer)`) sets only the hooks it needs:

```zig
.{
    .ctx = &state,                                  // passed back to every hook
    .containers = &.{ .{ .name = "card", .render = card } },
    .block = block,       // fn (ctx, w, i) !bool : true = handled
    .@"inline" = inl,     // fn (ctx, w, i) !bool
    .document = frame,    // fn (ctx, w) !bool    : the page / preamble
}
```

Extensions are consulted in order, and the first that handles a node wins.
Within one extension, a matching container comes before `block`. Three
patterns cover almost everything:

- **Replace:** render the node yourself and return `true`.
- **Wrap:** write something, call `w.defaultBlock(i)`, write something,
  and return `true`.
- **Decline:** return `false` for nodes you don't style.

Never call `w.block(i)` on the node you're handling. That re-enters your
own hook. Call `w.defaultBlock(i)` for the node and `w.blocks(i)` for its
children.

## Styling LaTeX

The LaTeX exporter writes hook macros where the HTML exporter writes a class.
A style is a `.sty` that defines them:

| Markdown               | LaTeX                                       | style it with                         |
|------------------------|---------------------------------------------|---------------------------------------|
| `::: name {title=T}`   | `\begin{zmdblock}{name}[T] … \end{zmdblock}` | `\zmdDefineBlock{name}{begin}{end}`   |
| `[text]{.cls}`         | `\zmdspan{cls}{text}`                       | `\zmdDefineSpan{cls}{… #1 …}`         |
| `> [!TIP] Title`       | `\begin{zmdblock}{callout-tip}[Title]`      | `\zmdDefineBlock{callout-tip}{…}{…}`  |

Inside a block's begin code, `\zmdtitle` is its title. An undefined block
is just its content, and an undefined span is just its text, so a document
always compiles and a style only adds.

Tight lists open with `\tightlist` (as in Pandoc), so a style decides
what "tight" means. Images go through `\zmdgraphic`, which scales them
down to the line width and to 70% of the page height.

**Raw blocks for other formats** (```` ```{=svg} ````, HTML blocks) go to
`Options.raw`, a `core.RawConverter`. It may turn a block into a file to
include (an SVG diagram rendered to PDF, say) or return null to leave
it out, with a warning. Without a converter, the block is left out with a
warning; nothing is dropped silently.

Numbered headings, figures and tables get `\zmdnum{counter}{number}` right
before them. That sets `\the<counter>` to the resolved number, so the PDF
shows the same "01", "2.1" and "A1" as the HTML. Cross-references print the
document's label text ("Section 01").

## Interactive widgets (HTML)

A `::: widget` runs in the HTML export; every other format shows its fallback
(the blocks in it that aren't its code, style or data), or nothing.

````markdown
---
widgets: [widgets/kit.js, widgets/kit.css]   # page scripts/styles (classic; may register widgets by name)
assets: [data/, img/logo.png]                # files widgets read; a directory: its files
---

::: widget {#rate height=150}                # inline: code, style and data in the Markdown
```js
export default function (root, { data, ui }) { … }
```
```css
#rate input { width: 100% }
```
```yaml
start: 40
```
Fallback: shown in print, e-readers, and until the widget mounts.
:::

::: widget {src=widgets/bars.js assets="data/reads.json"}   # a widget file
:::

::: widget {name=clock}                       # registered by a page script: zmd.widget("clock", mount)
:::
````

Code is written as a module and runs as a classic script (no bundler, and a
page opened from disk works): `export default` becomes the mount function;
without it the code is the function's body (`root`, `ctx` in scope);
`export` on helpers is dropped; `import` isn't supported. The mount function
gets `(root, ctx)`, `ctx = { id, name, data, ui, asset(path), json(path), text(path) }`.
```` ```{=js} ```` / ```` ```{=css} ```` blocks anywhere add page code and style.
Scripts written against the older `docma.widget` / `docma.widgets` globals
run unchanged.
Once mounted, a widget whose content is wider than its box is marked
`data-overflow`, with the width it needs in `--widget-need`, for a style to let
it break out (`.column` opts out; `zmd.fit(root)` measures again).

`html.Options.widgets` decides where files come from and go: `files`
(a `core.FileReader`) and `list` read them; with `out` (a `widgets.Sink`)
scripts, styles and assets are written beside the page and linked, else
everything is inline (assets as data URLs) in one file. `enabled = false`
writes fallbacks only (EPUB does). A flavor that writes its own frame calls
`w.widgetScripts()` before `</body>`.

## Adding a format

1. `src/exporters/<format>.zig` with `Options`, `Writer`, `Extension =
   core.Extension(Writer)` and `render`. Copy the dispatch section of
   `latex.zig`. It's about 30 lines and identical across formats.
2. `defaultBlock` and `defaultInline`: a `switch` over `node.Kind`. Start
   from `latex.zig`, since it's the smallest complete one.
3. Export it from `root.zig` (`exporters.<format>`) and add it to
   `zmd --to` in `cli.zig`.
4. Add tests at the bottom of the file: one for the whole dialect, one for an
   extension. Then compile real output from a document that uses every construct
   (`zmd --to <format> FILE`).
