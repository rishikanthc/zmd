---
title: "Markdown canvases"
author: Rishikanth Chandrasekaran
---

A **Markdown canvas** is an infinite-canvas document (cards placed on a 2-D
plane, joined by edges) stored as one ordinary Markdown file:

- the **body** is plain Markdown holding every text card's content, readable
  and editable in any Markdown editor;
- one **frontmatter key**, `canvas:`, holds the layout: positions, sizes,
  colors, edges, and where each card's Markdown sits in the body.

The layout is [JSON Canvas 1.0](https://jsoncanvas.org/spec/1.0/) (the format
of Obsidian's `.canvas` files) with one change: a text node points into the
body by byte range instead of carrying its text. A Markdown canvas and a
`.canvas` file can therefore represent the same canvas data. Conversion preserves
node content, geometry, edges, and extension fields, rather than JSON whitespace
or key formatting. The `canvas:` envelope and byte ranges are zmd's storage
extension; they are not part of the JSON Canvas 1.0 specification.

zmd supplies the data model, editing operations, and conversion tools. Your
application supplies the canvas interface and drawing code.

## Try a canvas

Download the [two-card JSON Canvas example](https://rishikanthc.com/apps/zmd/examples/project.canvas), then run:

```sh
zmd canvas from-canvas project.canvas > project.md
zmd canvas inspect project.md
zmd canvas to-canvas project.md > roundtrip.canvas
```

The first command moves text-card content into the Markdown body and stores
layout in frontmatter. The last command puts that content back into JSON Canvas
text nodes. Compare parsed JSON objects when checking the round trip.

The website build runs this conversion for you: [download the Markdown canvas](https://rishikanthc.com/apps/zmd/examples/project.md).
Open it in a text editor to see the cards' content. For spatial editing, load it
through the canvas API and render the nodes and edges in your own application.

## How content and layout fit together

```markdown
---
canvas: jc1.lZBNDoMgEEbvMmsWCNJY9t32AoYFFRSTVhokVWO4e8fW9Cdx0a6Yj8y8zLwZbiAzAk73DiTstC2s5oIzYWpR1ECg88b2IMsZWoMdOsO_OF0t1tGOEdOIBEoJTCDZ8g6tiQjjDGtn28ZFbCgwBN01OFdSwqhKZCWe2BZR_ESs_NkHnMvhTWfsC1_xLfz-r4VFTrJcJUXAmubThl1s1MFfjmjpZcev6XmZP3QPcSH4AZJKdw
---
# Alpha

First node.

- a list
- in a card

<!-- -->

- another list
```

Decoded (`zmd canvas inspect`), the value is:

```json
{"v":1,"hash":"6ae8ea35325df58f",
 "nodes":[
  {"id":"a1","type":"text","x":100,"y":200,"width":320,"height":180,"range":[0,20]},
  {"id":"b2","type":"text","x":500,"y":200,"width":320,"height":180,"color":"4","range":[22,20]},
  {"id":"c3","type":"text","x":900,"y":200,"width":320,"height":180,"range":[54,14]}],
 "edges":[{"id":"e1","fromNode":"a1","toNode":"b2","toEnd":"arrow"}]}
```

`a1` is body bytes `[0, 20)` (`# Alpha\n\nFirst node.`), `b2` is `[22, 42)`.
The `<!-- -->` between the two lists isn't part of either card. It keeps
other Markdown readers from merging them into one list (see
[Writing the body](https://rishikanthc.com/apps/zmd/canvas.html#writing-the-body)).

Out of scope: reconciling a body edited outside a canvas editor. A reader
detects that case (the body hash) and refuses or falls back; it doesn't try
to recover the layout.

## The file

The keywords MUST, SHOULD and MAY are as in RFC 2119.

**Frontmatter.** The file starts with a line `---` (trailing spaces
allowed) and the frontmatter runs to the next line that is `---` or `...`.
If there is no closing line, there's no frontmatter (and no canvas).

**The `canvas:` key** is a frontmatter line starting, at column 0, with
`canvas:` followed by a space, a tab or the end of the line. Its value is
the rest of that line, plus every following line that is indented or blank.
So any of these YAML forms works:

```yaml
canvas: jc1.AbC…                 # plain
canvas: "jc1.AbC…"               # quoted
canvas: |-                       # a block, for wrapping long values
  jc1.AbC…
  …
```

A reader reduces the value to the bare string by dropping whitespace,
quotes (`"`, `'`), a leading block indicator (`|`, `>`, with `-`/`+`/digits)
and `#` comments to the end of a line. None of those characters can occur in
the encoded string. Writers SHOULD emit the plain one-line form (zmd wraps
on request). Other frontmatter keys are the user's, and a writer MUST
leave them as they are.

**The body** is every byte after the line break that ends the closing
frontmatter line. All offsets are UTF-8 byte offsets from the start of the
body, never from the start of the file: the value's length changes on every
save, so file offsets would never be stable.

## The value

```
canvas-value = "jc1." base64url( deflate-raw( payload-json ) )
```

- `jc1.` names the codec (version 1). A reader MUST reject a codec tag it
  doesn't know. The `.` can't occur in base64url, so the tag is never
  ambiguous.
- base64url is RFC 4648 §5 (`A–Z a–z 0–9 - _`) without padding. Readers
  SHOULD tolerate trailing `=`.
- deflate-raw is RFC 1951 with no zlib or gzip framing (what a browser's
  `DecompressionStream("deflate-raw")` reads).
- payload-json is UTF-8 JSON as below.
- Readers SHOULD cap the decompressed size (zmd: 64 MiB by default).

## The payload

The payload is a JSON Canvas 1.0 document (`nodes`, `edges`, with their
fields as that spec defines them), with these differences:

| Key | Where | |
|---|---|---|
| `"v": 1` | top level | REQUIRED. The payload version. Readers MUST reject one they don't support. |
| `"hash": "…"` | top level | OPTIONAL (writers SHOULD include it). 16 lowercase hex digits: the first 8 bytes of SHA-256 of the body. |
| `"range": [start, length]` | text nodes | Takes the place of `"text"`: the node's Markdown is `body[start, start+length)`. Non-negative integers. |

The ranges:

- MUST lie within the body, MUST start and end on UTF-8 character
  boundaries, and MUST NOT overlap. They may come in any order.
- Body bytes outside every range are **separators**. They belong to no node,
  and a reader MUST ignore them.
- A text node MAY carry `"text"` inline instead of a range (a reader
  accepts it; writers SHOULD use ranges). Nodes of other types never have a
  range.

The rest follows JSON Canvas:

- The order of `nodes` is z-order (first = bottom).
- Ids are unique among nodes, and unique among edges.
- An edge's `fromNode`/`toNode` MUST name existing nodes.
- JSON Canvas 1.0 specifies integer `x`, `y`, `width`, and `height`. zmd also
  accepts finite fractional geometry; use integers when exchanging files with
  applications that enforce the standard strictly.
- Keys a reader doesn't know (on the canvas, a node or an edge) MUST be kept
  on a round trip. That is how applications extend the format, for example
  `"x-myapp": {...}`.
- Node types JSON Canvas doesn't define are kept with their fields.

The body order of text nodes is independent of z-order. Writers SHOULD put
them in reading order (zmd: top to bottom, then left to right, unless the
application passes an order).

## Reading

1. Split the file. With no `canvas:` key, the file is plain Markdown. zmd
   opens it as a canvas of one text node holding the whole body.
2. Decode the value. A malformed value is an error.
3. If `hash` is present and doesn't match the body, the body was edited
   outside a canvas editor. A reader SHOULD report this rather than slice
   stale ranges (zmd: `error.CanvasStale`, unless told not to check).
4. Validate the ranges, then slice each text node's Markdown out of the body.

Each text node is its own Markdown document: parse it alone. The body as a
whole is for other Markdown readers.

## Writing the body

The writer controls the separators, so it can make the body read correctly
everywhere. These rules are what zmd does. Readers don't depend on them;
they only ignore separators.

- Text nodes follow each other separated by at least one blank line. The
  body ends with a line break.
- When a blank line isn't enough to keep two neighbors apart, the writer
  inserts a **breaker**: an empty HTML comment block, `<!-- -->`, between
  blank lines. This happens with a list followed by a list, an indented
  paragraph after a list or footnote (it would continue the item), or two
  indented code blocks in a row.
- When a node leaves a construct open at its end, the writer appends the
  **closer** to the separator. Open constructs are a code fence, a `$$` or
  `\[` math block, an HTML block of start condition 1–5 (`</pre>`, `-->`,
  `?>`, `>`, `]]>`), or `:::` divs (innermost first). The node's own text
  stays as it was; inside a canvas the node is parsed alone, where the
  construct simply runs to its end.
- zmd chooses the lightest separator that works and checks the result by
  parsing. For every node, the joined body must parse into exactly the
  node's own top-level blocks, and no block may run into the next node. A
  node that can't be kept apart (rare, pathological input) is reported
  (`not_portable`) and still saved. Nothing is lost, because a canvas reader
  parses each node alone.

## Exporting canvas content

`canvas to-canvas` exports the layout and card content as JSON Canvas. The
ordinary `--to html`, `--to docx`, and other document exporters render the
Markdown body as a linear document; they do not draw the spatial canvas or its
edges. To export a specific card, pass that card's Markdown to the document
exporter. A spatial diagram export requires an application-level renderer.

The format's hash detects a body that no longer matches saved ranges; it is
not an authenticity check. Edit through `Model` or `MarkdownCanvas` when you
need to preserve the layout, and surface stale-layout errors to the user.

## Versioning

The codec tag (`jc1.`) versions the encoding; `"v"` versions the payload
schema. A more compact encoding (a binary payload, another compressor) gets
a new tag and leaves existing files readable.

## In zmd

`zmd.canvas` (`src/canvas/`) is the core. It does no I/O and reads no clock,
so it builds for wasm32-freestanding.

| | |
|---|---|
| `format` | `Canvas`/`Node`/`Edge`, `decode`/`encode` (`jc1.`), `parseJson`/`writeJson` (payload or JSON Canvas form), `bodyHash` |
| `file` | `split` (frontmatter, key, body), `load`, `save` (body in reading order, separators, ranges, hash, the key written into the existing frontmatter) |
| `jsoncanvas` | `.canvas` ⇄ canvas ⇄ Markdown canvas |
| `Model` | the live canvas an editor holds: nodes in z-order, edges, one `zmd.Document` per text node (incremental re-parse on every edit); `load`, `save`, `addNode`, `setNode`, `setRect`, `editText`, `moveNode`, `addEdge`, … |

```zig
var diag: zmd.canvas.Diagnostic = .{};
const m = try zmd.canvas.Model.load(gpa, bytes, .all, .{}, &diag);
defer m.destroy();
_ = try m.editText(i, at, del, "typed");          // → zmd.Change, as Document.edit
try m.setRect(i, x, y, w, h);
const saved = try m.save(arena, .{}, &diag);       // saved.bytes: the .md file
```

- **C** (`include/zmd.h`): `ZmdCanvas` with `zmd_canvas_load`/`_save`/
  `_node`/`_add_node`/`_set_rect`/`_add_edge`/…; `zmd_canvas_node_doc`
  returns the text node's `ZmdDoc*`, edited with the usual `zmd_doc_*` calls.
- **Swift**: `MarkdownCanvas`, where `document(at:)` is the card's
  `MarkdownDocument`. These live objects are not thread-safe; serialize edits and
  saves in the host application.
- **wasm**: an app writes its own shim around `zmd.canvas.Model`, as mdpad
  does around `zmd.Document`. `Examples/canvas-wasm/` is a reference shim
  with a Node smoke test (`zig build test-canvas-wasm`).
- **CLI**: `zmd canvas inspect FILE.md`, `zmd canvas to-canvas FILE.md`,
  `zmd canvas from-canvas FILE.canvas`.
- **Fuzzer**: `zig build fuzz-canvas && zig-out/bin/zmd-fuzz-canvas SECONDS`
  (lossless, idempotent round trips; mutated input fails cleanly).
