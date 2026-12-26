#!/usr/bin/env python3
"""Assemble the docs shell; zmd renders every article and downloadable export."""
import argparse
import html
import json
import re
import shutil
import subprocess
from pathlib import Path
from urllib.parse import urlsplit, urljoin

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / 'docs/site'
PAGES = [
    ('index', 'Introduction', 'Start here', SITE / 'content/index.md'),
    ('getting-started', 'Getting started', 'Start here', SITE / 'content/getting-started.md'),
    ('parsing', 'Parsing & editing', 'Build with zmd', SITE / 'content/parsing.md'),
    ('canvas', 'Canvases', 'Build with zmd', ROOT / 'docs/canvas.md'),
    ('templates', 'Templates', 'Build with zmd', ROOT / 'docs/templates.md'),
    ('exports', 'Exporting documents', 'Build with zmd', SITE / 'content/exports.md'),
    ('customization', 'Customizing exports', 'Build with zmd', SITE / 'content/customization.md'),
    ('compatibility', 'Compatibility & limits', 'Reference', SITE / 'content/compatibility.md'),
    ('template-divergences', 'Template compatibility', 'Reference', ROOT / 'docs/template-divergences.md'),
    ('exporter-api', 'Exporter API', 'Reference', ROOT / 'docs/exporters.md'),
    ('internals', 'Parser internals', 'Reference', ROOT / 'docs/internals.md'),
]
# Keep summaries specific to the visible guide; reused for search and sharing.
DESCRIPTIONS = {
    'index': 'zmd is an open-source Markdown engine in Zig with C and Swift bindings, incremental parsing, customizable exports, Markdown canvases, and templates.',
    'getting-started': 'Install zmd with Homebrew or build from source. Convert Markdown with the CLI and integrate the engine into Zig, C, or Swift applications.',
    'parsing': 'Parse Markdown into a source-mapped syntax tree and apply incremental edits with zmd. Learn UTF-8 ranges, live documents, and editor integration.',
    'canvas': 'Store JSON Canvas 1.0 layout and card content in one Markdown file. Convert canvases and edit cards with zmd APIs and command-line tools.',
    'templates': 'Generate Markdown from JSON data using zmd template: variables, filters, loops, custom filters, and a pipeline to export the rendered document.',
    'exports': 'Export Markdown to HTML, DOCX, EPUB, LaTeX, Typst, and JSON with zmd. Learn the CLI, shared document resolution, and each format’s limits.',
    'customization': 'Customize zmd exports with HTML renderer hooks, CSS, and format-specific options. Follow the documentation site’s working custom renderer example.',
    'compatibility': 'Review zmd’s CommonMark coverage, Markdown extensions, platform support, export limitations, and integration considerations before adopting it.',
    'template-divergences': 'Compare zmd templates with the knap reference implementation: intentional differences, supported behavior, and portability considerations.',
    'exporter-api': 'Use zmd’s resolved-document and exporter APIs in Zig, C, and Swift to produce HTML, LaTeX, Typst, JSON, EPUB, and DOCX.',
    'internals': 'Understand zmd’s parser architecture, source ranges, incremental editing, and document data structures for contributors and integrators.',
}


def canonical_url(base, slug):
    return urljoin(base, '' if slug == 'index' else slug + '.html')


FORMATS = [('html', 'html', 'HTML'), ('docx', 'docx', 'Word / DOCX'), ('epub', 'epub', 'EPUB'),
           ('latex', 'tex', 'LaTeX source'), ('typst', 'typ', 'Typst source'), ('json', 'json', 'JSON')]


def run(*args):
    return subprocess.check_output([str(a) for a in args], cwd=ROOT)


def text(markup):
    return html.unescape(re.sub('<[^>]+>', '', markup))


def link_target(source, target, base_url, portable=False):
    """Resolve links relative to their Markdown source, including published guides."""
    url = urlsplit(target)
    if url.scheme or url.netloc:
        return target
    page_by_source = {path.resolve(): slug + '.html' for slug, _, _, path in PAGES}
    if not url.path:
        return urljoin(base_url, page_by_source[source.resolve()] + target) if portable else target
    candidates = [(source.parent / url.path).resolve(), (ROOT / url.path).resolve()]
    for candidate in candidates:
        if candidate in page_by_source:
            target = page_by_source[candidate] + ('#' + url.fragment if url.fragment else '')
            break
        if candidate.is_relative_to(ROOT / 'docs/examples'):
            target = 'examples/' + str(candidate.relative_to(ROOT / 'docs/examples'))
            break
        if candidate.is_relative_to(ROOT) and candidate.exists():
            kind = 'tree' if candidate.is_dir() else 'blob'
            return f'https://github.com/rishikanthc/zmd/{kind}/main/{candidate.relative_to(ROOT)}' + ('#' + url.fragment if url.fragment else '')
    return urljoin(base_url, target) if portable else target


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/docs')
    parser.add_argument('--url', default='https://rishikanthc.com/apps/zmd/')
    args = parser.parse_args()
    args.url = args.url.rstrip('/') + '/'
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    (out / 'downloads').mkdir(exist_ok=True)
    shutil.copytree(SITE / 'assets', out / 'assets', dirs_exist_ok=True)
    examples = out / 'examples'
    shutil.copytree(ROOT / 'docs/examples', examples, dirs_exist_ok=True)
    cli = ROOT / 'zig-out/bin/zmd'
    (examples / 'project.md').write_bytes(run(cli, 'canvas', 'from-canvas', examples / 'project.canvas'))
    (examples / 'report.md').write_bytes(run(cli, 'template', 'render', examples / 'report.template.md', '--data', examples / 'report.json'))
    (examples / 'report.html').write_bytes(run(cli, '--to', 'html', examples / 'report.md'))
    version = re.search(r'\.version = "([^"]+)"', (ROOT / 'build.zig.zon').read_text())[1]
    for position, (slug, label, group, source) in enumerate(PAGES):
        md = source.read_text()
        fragment = run(ROOT / 'zig-out/bin/zmd-docs-render', source).decode()
        # Keep the repository guides as the single source for the website.
        for target in re.findall(r'href="([^"]+)"', fragment):
            resolved = link_target(source, html.unescape(target), args.url)
            fragment = fragment.replace(f'href="{target}"', f'href="{html.escape(resolved, quote=True)}"')
        title_match = re.search(r'<h1[^>]*>(.*?)</h1>', fragment, re.S)
        title = text(title_match[1]) if title_match else label
        used = set()
        def heading(match):
            level, attrs, body = match.groups()
            existing = re.search(r'\bid="([^"]+)"', attrs)
            anchor = existing[1] if existing else re.sub(r'[^a-z0-9]+', '-', text(body).lower()).strip('-') or 'section'
            original = anchor
            n = 2
            while anchor in used:
                anchor = f'{original}-{n}'
                n += 1
            used.add(anchor)
            if not existing:
                attrs += f' id="{anchor}"'
            return f'<h{level}{attrs}>{body}<a class="heading-anchor" href="#{anchor}" aria-label="Link to {html.escape(text(body), quote=True)}">#</a></h{level}>'
        fragment = re.sub(r'<h([23])([^>]*)>(.*?)</h\1>', heading, fragment, flags=re.S)
        # Resolve relative documentation links for portable downloaded documents.
        export_md = re.sub(r'\]\(([^ )]+)\)', lambda m: '](' + link_target(source, m[1], args.url, portable=True) + ')', md)
        # Promote the article heading to document metadata, avoiding a duplicate
        # title while giving EPUB/DOCX/HTML readers a useful document name.
        export_md = '---\ntitle: ' + json.dumps(title) + '\nauthor: Rishikanth Chandrasekaran\n---\n\n' + re.sub(r'^# [^\n]+\n', '', export_md, count=1, flags=re.M).lstrip()
        (out / 'downloads' / f'{slug}.md').write_text(export_md)
        temporary = out / 'downloads' / f'.{slug}.md'
        temporary.write_text(export_md)
        try:
            for fmt, ext, _ in FORMATS:
                (out / 'downloads' / f'{slug}.{ext}').write_bytes(run(ROOT / 'zig-out/bin/zmd', '--to', fmt, temporary))
        finally:
            temporary.unlink()
        navigation = ''
        short_labels = {'parsing': 'Parsing', 'exports': 'Exports', 'customization': 'Customization'}
        for other, name, group, _ in PAGES:
            if group == 'Reference':
                continue
            active = ' aria-current="page"' if other == slug else ''
            navigation += f'<a href="{other}.html"{active}>{html.escape(short_labels.get(other, name))}</a>'
        references = ''.join(f'<a href="{other}.html">{html.escape(name)}</a>' for other, name, group, _ in PAGES if group == 'Reference')
        download_links = ''.join(f'<a download href="downloads/{slug}.{ext}">{name}</a>' for _, ext, name in FORMATS)
        download_links += f'<a download href="downloads/{slug}.md">Markdown</a>'
        previous = PAGES[position - 1] if position else None
        following = PAGES[position + 1] if position + 1 < len(PAGES) else None
        pager = ''.join(f'<a class="{direction.lower()}" href="{p[0]}.html"><span>{direction}</span>{html.escape(p[1])}</a>' for direction, p in [('Previous', previous), ('Next', following)] if p)
        source_url = 'https://github.com/rishikanthc/zmd/blob/main/' + str(source.relative_to(ROOT))
        canonical = canonical_url(args.url, slug)
        page_title = 'zmd — Markdown engine, incremental parsing & exports' if slug == 'index' else title + ' · zmd'
        description = DESCRIPTIONS[slug]
        structured = {
            '@context': 'https://schema.org',
            '@type': 'TechArticle',
            '@id': canonical + '#article',
            'url': canonical,
            'headline': title,
            'description': description,
            'inLanguage': 'en',
            'mainEntityOfPage': canonical,
            'author': {'@type': 'Person', 'name': 'Rishikanth Chandrasekaran', 'url': 'https://rishikanthc.com/'},
            'isPartOf': {'@type': 'WebSite', '@id': args.url + '#website', 'name': 'zmd documentation', 'url': args.url},
            'about': {
                '@type': 'SoftwareSourceCode', '@id': args.url + '#zmd', 'name': 'zmd',
                'description': DESCRIPTIONS['index'], 'url': args.url,
                'codeRepository': 'https://github.com/rishikanthc/zmd',
                'programmingLanguage': 'Zig', 'version': version,
                'license': 'https://github.com/rishikanthc/zmd/blob/main/LICENSE',
            },
        }
        # Escape HTML delimiters so future content cannot terminate the script.
        structured_json = json.dumps(structured, ensure_ascii=False).replace('<', '\\u003c').replace('>', '\\u003e').replace('&', '\\u0026')
        page = f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(page_title)}</title><meta name="description" content="{html.escape(description, quote=True)}">
<meta name="generator" content="zmd {version}"><link rel="canonical" href="{html.escape(canonical, quote=True)}">
<meta property="og:type" content="article"><meta property="og:site_name" content="zmd documentation">
<meta property="og:title" content="{html.escape(page_title, quote=True)}"><meta property="og:description" content="{html.escape(description, quote=True)}">
<meta property="og:url" content="{html.escape(canonical, quote=True)}"><meta property="og:locale" content="en_US">
<meta name="twitter:card" content="summary"><meta name="twitter:title" content="{html.escape(page_title, quote=True)}">
<meta name="twitter:description" content="{html.escape(description, quote=True)}">
<link rel="alternate" type="text/markdown" title="Markdown source" href="downloads/{slug}.md">
<link rel="sitemap" type="application/xml" href="sitemap.xml">
<script type="application/ld+json">{structured_json}</script>
<link rel="icon" href="assets/favicon.svg" type="image/svg+xml"><link rel="preload" href="assets/fonts/InclusiveSans.woff2" as="font" type="font/woff2" crossorigin>
<link rel="stylesheet" href="assets/docs.css"><script defer src="assets/docs.js"></script>
</head><body><a class="skip" href="#content">Skip to content</a><div class="page">
<header class="masthead"><a class="wordmark" href="index.html">zmd</a><nav aria-label="Project links"><a href="https://github.com/rishikanthc/zmd">GitHub</a><a href="https://mdpad.ink/">mdpad</a></nav></header>
<nav class="chapters" aria-label="Documentation">{navigation}</nav>
<main id="content"><article>{fragment}</article>
<section class="downloads" aria-labelledby="download-heading"><h2 id="download-heading">Read this page in another format</h2><p>{download_links}</p><p class="source-note">Generated by zmd from the same content. <a href="{source_url}">View source</a>.</p></section>
<nav class="pager" aria-label="Adjacent pages">{pager}</nav></main>
<footer><nav aria-label="Reference">{references}</nav><p>zmd {version} · Apache-2.0 · By <a href="https://rishikanthc.com/">Rishikanth Chandrasekaran</a></p><p>Written in Markdown. Rendered with zmd.</p></footer>
</div></body></html>'''
        (out / f'{slug}.html').write_text(page)
    revision = run('git', 'rev-parse', 'HEAD').decode().strip()
    (out / 'build-info.json').write_text(json.dumps({'commit': revision, 'version': version}) + '\n')
    (out / '.nojekyll').touch()
    (out / 'sitemap.xml').write_text('<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">' + ''.join(f'<url><loc>{html.escape(canonical_url(args.url, slug))}</loc></url>' for slug, *_ in PAGES) + '</urlset>')
    print(f'Built {len(PAGES)} pages and {len(PAGES) * len(FORMATS)} exports in {out}')


if __name__ == '__main__':
    main()
