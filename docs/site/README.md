# zmd documentation website

The website is generated from Markdown by zmd itself. `render.zig` uses the
HTML exporter extension API for note containers and unnumbered web headings.
Python assembles the site shell and invokes the standard CLI for downloads.
There is no second Markdown parser and no JavaScript framework.

## Build and preview

Requires Zig 0.17.1 and Python 3.10 or newer.

```sh
zig build install docs-render -Doptimize=ReleaseFast
python3 scripts/build-docs.py
python3 scripts/check-docs.py
python3 -m http.server 8080 --directory dist/docs
```

Open http://localhost:8080. Output is in `dist/docs/` (gitignored). Each page has
six exports plus its Markdown source under `downloads/`. Relative links between
chapters are made absolute in downloads so they still work outside the website.
The top heading becomes title metadata in downloadable source, so readers have
a document title without a duplicate heading. Downloaded Markdown reproduces
the downloadable exports when passed to `zmd --to`.
The website uses custom headings and notes; downloads use default exporters.
LaTeX and Typst are source downloads, not compiled PDFs.

Edit introductory chapters in `content/`, presentation in `assets/`, and page
ordering in `scripts/build-docs.py`. The reference chapters use the existing
`docs/canvas.md`, `docs/templates.md`, `docs/template-divergences.md`,
`docs/exporters.md`, and `docs/internals.md` directly. Runnable inputs live in
`docs/examples/`; the site build generates their canvas and template outputs. The content, generated code,
and artifact structure checks run before publication. Layout and reader behavior
should also be checked in a browser when changing styles or templates.

## Deployment

The `Documentation` workflow generates the static bundle and publishes only
its output to the `docs-site` branch. Pull requests build and validate without
publishing. The generated branch is independent of version tags and releases.

The personal website repository (`rishikanthc/my-website`, local project rcweb)
downloads that generated branch after its own build and places it at
`build/apps/zmd/`. No Zig toolchain or zmd source compilation is needed there.
The canonical address is https://rishikanthc.com/apps/zmd/.

The personal-site CI checks hourly for a newer docs bundle and deploys if one
exists. Pushes and manual runs also include the latest bundle. To publish a docs
change immediately, wait for the zmd Documentation workflow, then dispatch the
personal site's deployment workflow. No DNS changes are needed.

## Typography

The reading layout follows mdpad's compact sans mode: self-hosted Inclusive Sans at
17px with 1.52 line spacing, .75em paragraph gaps, .12em list spacing, and a
38em measure, plus Geist Mono for code. The paper and ink colors come from mdpad's Flexoki-based palette. Font OFL files
and the Flexoki MIT license are included under `assets/`. Navigation and
exports are ordinary text links; there are no persistent side panels or
application controls around the article.

## Search and answer-engine discovery

Every article is delivered as static HTML with a unique description, canonical URL,
Open Graph/Twitter summary metadata, and TechArticle JSON-LD describing the visible
content and the zmd source project. Alternate Markdown links expose the same content
for readers and tools. Keep summaries in `DESCRIPTIONS` aligned with their guides.
The introduction answers common integration and export questions with links to the
full contracts and limitations; avoid unsupported performance or compatibility claims.

`sitemap.xml` lists the canonical documentation pages. The host's root `robots.txt`
references this sitemap as well as the personal-site sitemap. A robots.txt inside
`/apps/zmd/` would not control crawling. Downloads remain reproducible zmd output;
they are not included in the sitemap. The validator checks metadata consistency,
unique descriptions, JSON-LD, and sitemap coverage along with links and exports.
These changes support discovery; they do not guarantee indexing or AI citations.
