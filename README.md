# zmd

A Markdown parser and document toolkit in Zig. It produces a flat,
source-mapped AST meant for editors (live styling, outlines, incremental
re-parsing) and exports resolved documents to HTML, LaTeX, Typst, JSON, EPUB
and DOCX. Bindings for C and Swift are included.

[Documentation](https://rishikanthc.com/apps/zmd/) ·
[Live editing demo](https://mdpad.ink/)

The documentation is rendered by zmd itself. Every page can be downloaded in
all six export formats, and the site includes a working custom exporter example.
See [docs/site/README.md](docs/site/README.md) to build or contribute to the site.

- CommonMark 0.31.2: 652/652 spec examples. GFM tables, strikethrough, task
  lists and autolinks.
- Linear time on adversarial input, no recursion proportional to nesting.
  Fuzzed with bounds checks on.
- Parse throughput on par with md4c while building a full AST
  ([benchmarks](#benchmarks)).
- Every node carries a content range and an outer range (markup included)
  in UTF-8 bytes, with UTF-16 helpers for TextKit.
- Incremental: an edit re-parses only the blocks it can affect and reports
  which ones. A keystroke costs 1–20 µs where a full parse of the same file
  costs 25 µs–1 ms.
- Opt-in extensions: `$math$`, `[[wiki links]]`, `> [!NOTE]` callouts, YAML
  frontmatter, footnotes, and structural publishing extensions (`{#id .class}`
  attributes, `:::` containers, definition lists, captions, `[@id]`
  cross-references and citations).
- Markdown canvases: a JSON Canvas 1.0 layout stored in a Markdown file's
  frontmatter ([docs/canvas.md](docs/canvas.md)).
- A template language for turning data into Markdown, `zmd template`, ported
  from [knap](https://github.com/obsidianmd/knap) ([docs/templates.md](docs/templates.md)).

## Install

With Homebrew (macOS and Linux):

```sh
brew install rishikanthc/tap/zmd
```

This installs the `zmd` command line tool, `libzmd.a` and the C headers. To
build from source instead, see below.

## Building

Requires Zig 0.17-dev (tested with `0.17.0-dev.2264+230c63650`).

```sh
zig build                    # zig-out/lib/libzmd.a, zig-out/include/, zig-out/bin/zmd
zig build test               # Zig unit tests, C API tests, template tests
zig build --help             # all steps (fuzzers, benchmarks, Apple slices, wasm)
```

`-Dtemplates=false` builds the static library without the template engine
(and without PCRE2).

## Command line

```sh
zmd note.md                       # HTML (GFM); --commonmark, --all pick a preset
zmd --ast note.md                 # the node tree
zmd --to latex paper.md > paper.tex
zmd --to docx report.md > report.docx   # html, latex, typst, json, epub, docx
zmd canvas to-canvas board.md > board.canvas
zmd template render note.tpl.md --data post.json   # templates: docs/templates.md
```

Input is FILE or stdin. Without `--to` the output is the raw parse as HTML;
with `--to` the document is resolved (numbering, cross-references,
citations) and exported.

## Zig

Add the package with `zig fetch --save git+https://github.com/<owner>/zmd`,
then import the module:

```zig
const zmd = b.dependency("zmd", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zmd", zmd.module("zmd"));
```

Parse to nodes and render HTML:

```zig
var p = zmd.Parser.init(gpa);            // reusable; keeps its scratch buffers
defer p.deinit();
var nodes: std.ArrayList(zmd.Node) = .empty;
defer nodes.deinit(gpa);
try p.parse(src, .gfm, &nodes);          // .commonmark, .gfm, .all, or custom Options
try zmd.html.render(gpa, &out, src, nodes.items);
```

A live document that re-parses incrementally:

```zig
const doc = try zmd.Document.create(gpa, src, .gfm);
defer doc.destroy();
const change = try doc.edit(offset, deleted_len, "inserted text");
// change: the node slice and byte range that were re-parsed
```

Export a resolved document:

```zig
const d = try zmd.doc.build(arena, src, .{});    // all-extensions preset by default
const out = try zmd.exporters.latex.render(arena, &d, .{ .standalone = true });
// out.bytes, out.warnings
```

Every exporter has the shape `render(arena, *const Doc, Options) !Output`
and accepts extensions that override how individual nodes are written.
See [docs/exporters.md](docs/exporters.md).

## C

`include/zmd.h` and `libzmd.a`. The library doesn't link libc at build time;
`malloc`/`free` resolve against the host.

```c
ZmdDoc *doc = zmd_doc_new(ZMD_OPT_GFM);
zmd_doc_set_text(doc, text, len);

size_t n;
const ZmdNode *nodes = zmd_doc_nodes(doc, &n);   // pre-order, valid until the next edit

zmd_doc_edit(doc, off, del_len, ins, ins_len);   // incremental

char *html = zmd_doc_render_html(doc, NULL);
zmd_free(html);
zmd_doc_free(doc);
```

Functions return `ZMD_OK` (0) or a negative code (`ZMD_ENOMEM`,
`ZMD_ETOOBIG`, `ZMD_EINVAL`). The template engine's API is in
`include/zmd_template.h`.

## Swift

The Swift package wraps the static library, which ships as an XCFramework.

```sh
scripts/make-xcframework.sh       # dist/CZmd.xcframework (macOS, iOS, iOS simulator)
swift build && swift test
```

```swift
import Zmd

let doc = MarkdownDocument(text, options: [.gfm, .math, .wikiLinks])

doc.walk { node, event in
    guard event == .enter else { return .continue }
    if node.kind == .strong { storage.addAttribute(.font, value: bold, range: node.nsRange) }
    for r in node.markupRanges { storage.addAttribute(.foregroundColor, value: dim, range: doc.nsRange(r)) }
    return .continue
}

// On each keystroke: apply the edit and restyle only what was re-parsed.
let change = try doc.replace(utf16Range: editedRange, with: replacement)
restyle(doc.nsRange(change.range))
```

`walk` is iterative, so deep nesting can't overflow the stack. `Node` values
are snapshots; using one after the document changed traps.

`Package.swift` points at the locally built `dist/CZmd.xcframework`. To
distribute, attach the zipped XCFramework to a release and switch the
`binaryTarget` to `url:` + `checksum:`.

## The AST

One array of 36-byte nodes in pre-order. A node's descendants follow it
contiguously, its first child is the next element, and `next` links
siblings. Nodes hold no pointers, so the array crosses the C ABI without
copying.

```c
typedef struct ZmdNode {
    uint16_t kind, flags;
    uint32_t parent, next;          // ZMD_NONE = none
    uint32_t off, len;              // content: "bold"
    uint32_t outer_off, outer_len;  // outer:   "**bold**"
    uint32_t aux_off, aux_len;      // URL, info string, label, task box "[ ]"
} ZmdNode;
```

The difference between the outer and content ranges is the markup an editor
dims. A task item's `aux` range is its `[ ]` box, so toggling it is a one-byte
edit. Node kinds and flags are defined in [`include/zmd.h`](include/zmd.h),
[`src/node.zig`](src/node.zig) and
[`Sources/Zmd/Node.swift`](Sources/Zmd/Node.swift).

How parsing and incremental re-parsing work, including the exact contract
of an edit's change report, is in [docs/internals.md](docs/internals.md).

## Benchmarks

Apple M4 Pro, best of 7, MB/s. `bench/run-all.sh` reproduces the numbers.
*zmd parse* builds the full AST; *md4c parse* runs md4c's SAX parser with
no-op callbacks. Both with GFM and math.

| corpus | size | parse: zmd | parse: md4c | html: zmd | html: md4c |
|---|---|---|---|---|---|
| real-docs | 756K | 463 | 481 | 280 | 340 |
| local | 4174K | 595 | 554 | 415 | 418 |
| notes | 1024K | 408 | 370 | 262 | 277 |
| prose | 1024K | 1983 | 1326 | 1248 | 907 |
| inline | 1024K | 162 | 169 | 105 | 126 |
| mixed | 1024K | 339 | 326 | 215 | 228 |
| spec | 200K | 753 | 601 | 373 | 371 |

`real-docs` is Homebrew's documentation, `local` a 4 MB collection of
personal notes, `spec` the CommonMark spec; the rest are synthetic
(`bench/make_corpus.py`).

Keystroke cost, median µs, full re-parse → incremental
(`zig build bench-typing`; measured with structural extensions enabled and wiki links disabled):

| corpus | 20 KB | 200 KB | whole file |
|---|---|---|---|
| real-docs | 23.9 → 1.0 | 268 → 8.6 | 1633 → 40.9 (756 KB) |
| notes | 46.8 → 1.6 | 480 → 10.5 | 2550 → 51.4 (1 MB) |
| inline | 104 → 3.5 | 1116 → 21.9 | 6280 → 104 (1 MB) |

Conformance, using md4c's test files:

| suite | zmd | md4c 0.5.2 |
|---|---|---|
| CommonMark 0.31.2 | 652/652 | 649/652 |
| GFM tables | 11/12 | 12/12 |
| strikethrough | 5/5 | 5/5 |
| task lists | 5/5 | 5/5 |
| LaTeX math | 4/6 | 6/6 |
| wiki links | 17/23 | 23/23 |
| permissive autolinks | 10/14 | 14/14 |

The extension differences are deliberate: zmd follows github.com for pipes
inside code spans and bare-link boundaries, treats a `$$` line as a display
math block, and doesn't parse formatting inside wiki-link labels.

Adversarial inputs at n = 100,000 run in 5–20 ms (`bench/pathological.py`),
and a 5,000-deep nested list in 0.14 s.

## Testing

GitHub Actions runs the unit, C API, and template suites on Linux and macOS
for every pull request and push to `main`. CI also tests the Markdown-only
library (`-Dtemplates=false`), smoke-tests the release CLI, and runs a short
incremental edit fuzz check against full parsing. The workflow uses Zig 0.17.1,
matching the release builds.

- `zig build test`: unit tests, C API tests, and the template parity suite
  against goldens recorded from the TypeScript reference.
- `zig build fuzz`, `fuzz-edit` and `fuzz-canvas` build fuzzers (ReleaseSafe).
  The edit fuzzer compares every incremental edit with a full parse; Debug
  builds of `Document` run the same check after each edit.
- `zig build test-canvas-wasm` builds the reference wasm module and runs its
  Node smoke test.

## Limitations

- Incremental re-parsing resumes inside one level of container. An edit
  inside a container nested in another (a list inside a quote) re-parses
  the whole nested container.
- An edit next to a link reference definition, or one that may open or
  close frontmatter, takes a full parse.
- Link titles aren't stored in the AST; `link.titleAfter` recovers them from
  the source.
- Unicode case folding for reference labels covers Latin, Greek and Cyrillic.
- The iOS slices are built and checked but haven't been linked into an iOS
  app.

## Layout

```
src/            Zig sources; root.zig is the public API
  syntax/       block and inline parsing
  doc/          resolved documents: numbering, notes, citations, tables
  exporters/    html latex typst json epub docx, syntax highlighting
  canvas/       Markdown canvases
  template/     template engine
include/        C headers
Sources/Zmd/    Swift wrapper
tests/          C and Swift tests, template fixtures and goldens
bench/          benchmarks, fuzzers, conformance runner
Examples/       Swift demo, canvas wasm shim
docs/           format specs and design notes
third_party/    PCRE2
```

## License

Apache-2.0, see [LICENSE](LICENSE). Third-party code (PCRE2, knap, md4c
data) keeps its own license; see [NOTICE](NOTICE).
