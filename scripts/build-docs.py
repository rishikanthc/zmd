#!/usr/bin/env python3
"""Assemble the docs shell; zmd renders every article and downloadable export."""
import argparse
import html
import json
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / 'docs/site'
PAGES = [
    ('index', 'Introduction', 'Start here', SITE / 'content/index.md'),
    ('getting-started', 'Getting started', 'Start here', SITE / 'content/getting-started.md'),
    ('parsing', 'Parsing & editing', 'Build with zmd', SITE / 'content/parsing.md'),
    ('exports', 'Exporting documents', 'Build with zmd', SITE / 'content/exports.md'),
    ('customization', 'Customizing exports', 'Build with zmd', SITE / 'content/customization.md'),
    ('compatibility', 'Compatibility & limits', 'Reference', SITE / 'content/compatibility.md'),
    ('exporter-api', 'Exporter API', 'Reference', ROOT / 'docs/exporters.md'),
    ('internals', 'Parser internals', 'Reference', ROOT / 'docs/internals.md'),
]
FORMATS = [('html', 'html', 'HTML'), ('docx', 'docx', 'Word / DOCX'), ('epub', 'epub', 'EPUB'),
           ('latex', 'tex', 'LaTeX source'), ('typst', 'typ', 'Typst source'), ('json', 'json', 'JSON')]


def run(*args):
    return subprocess.check_output([str(a) for a in args], cwd=ROOT)


def text(markup):
    return html.unescape(re.sub('<[^>]+>', '', markup))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/docs')
    parser.add_argument('--url', default='https://rishikanthc.com/apps/zmd/')
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    (out / 'downloads').mkdir(exist_ok=True)
    shutil.copytree(SITE / 'assets', out / 'assets', dirs_exist_ok=True)
    version = re.search(r'\.version = "([^"]+)"', (ROOT / 'build.zig.zon').read_text())[1]
    search = []
    for position, (slug, label, group, source) in enumerate(PAGES):
        md = source.read_text()
        fragment = run(ROOT / 'zig-out/bin/zmd-docs-render', source).decode()
        # Reference chapters also contain repository-relative source links.
        for target in re.findall(r'href="([^"]+)"', fragment):
            if (ROOT / target).is_file():
                fragment = fragment.replace(f'href="{target}"', f'href="https://github.com/rishikanthc/zmd/blob/main/{target}"')
        title_match = re.search(r'<h1[^>]*>(.*?)</h1>', fragment, re.S)
        title = text(title_match[1]) if title_match else label
        toc = []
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
            toc.append((level, anchor, text(body)))
            return f'<h{level}{attrs}>{body}<a class="heading-anchor" href="#{anchor}" aria-label="Link to {html.escape(text(body), quote=True)}">#</a></h{level}>'
        fragment = re.sub(r'<h([23])([^>]*)>(.*?)</h\1>', heading, fragment, flags=re.S)
        # Resolve relative documentation links for portable downloaded documents.
        export_md = re.sub(r'\]\(([a-z-]+\.html(?:#[^ )]+)?)\)', lambda m: '](' + args.url.rstrip('/') + '/' + m[1] + ')', md)
        export_md = re.sub(r'\]\(([^ )]+)\)', lambda m: '](https://github.com/rishikanthc/zmd/blob/main/' + m[1] + ')' if (ROOT / m[1]).is_file() else m[0], export_md)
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
        last_group = None
        for other, name, category, _ in PAGES:
            if category != last_group:
                navigation += f'<p class="nav-label">{category}</p>'
                last_group = category
            active = ' aria-current="page"' if other == slug else ''
            navigation += f'<a href="{other}.html"{active}>{html.escape(name)}</a>'
        download_links = ''.join(f'<a download href="downloads/{slug}.{ext}"><span>{name}</span><span class="file-ext">.{ext}</span></a>' for _, ext, name in FORMATS)
        download_links += f'<a download href="downloads/{slug}.md"><span>Markdown source</span><span class="file-ext">.md</span></a>'
        toc_links = ''.join(f'<a class="toc-level-{level}" href="#{anchor}">{html.escape(name)}</a>' for level, anchor, name in toc if level == '2')
        previous = PAGES[position - 1] if position else None
        following = PAGES[position + 1] if position + 1 < len(PAGES) else None
        pager = ''.join(f'<a class="{direction.lower()}" href="{p[0]}.html"><span>{direction}</span>{html.escape(p[1])}</a>' for direction, p in [('Previous', previous), ('Next', following)] if p)
        source_url = 'https://github.com/rishikanthc/zmd/blob/main/' + str(source.relative_to(ROOT))
        page = f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(title)} · zmd</title><meta name="description" content="zmd documentation: {html.escape(title, quote=True)}. An incremental Markdown engine with customizable multi-format exports.">
<meta name="generator" content="zmd {version}"><link rel="canonical" href="{args.url}{'' if slug == 'index' else slug + '.html'}">
<link rel="icon" href="assets/favicon.svg" type="image/svg+xml"><link rel="stylesheet" href="assets/docs.css"><script defer src="assets/docs.js"></script>
</head><body><a class="skip" href="#content">Skip to content</a>
<header class="topbar"><a class="brand" href="index.html"><span class="brand-mark" aria-hidden="true">z</span>zmd<span class="brand-divider">/</span><span class="brand-description">Documentation</span></a><nav aria-label="External links"><a href="https://mdpad.ink/">Try mdpad</a><a href="https://github.com/rishikanthc/zmd">GitHub</a></nav><button class="mobile-menu" aria-expanded="false" aria-controls="sidebar">Menu</button></header>
<div class="layout"><aside class="sidebar" id="sidebar"><label class="search-label" for="doc-search">Find in the docs</label><div class="search-box"><span aria-hidden="true">⌕</span><input id="doc-search" type="search" placeholder="Search documentation" autocomplete="off"><kbd>/</kbd></div><div id="search-results" hidden aria-live="polite"></div><nav aria-label="Documentation">{navigation}</nav><div class="sidebar-bottom"><span class="version">v{version}</span><span>Apache-2.0</span><a href="https://rishikanthc.com/">A project by Rishikanth</a></div></aside>
<main id="content"><div class="article-meta"><span>{group}</span><div class="article-tools"><a href="{source_url}">View source</a><details class="export-menu"><summary>Export this page <span aria-hidden="true">⌄</span></summary><div class="export-panel"><p>Same Markdown. Different formats.</p>{download_links}</div></details></div></div><article>{fragment}</article><div class="page-end"><span>Rendered with zmd</span><a href="https://github.com/rishikanthc/zmd/issues">Suggest an improvement</a></div><nav class="pager" aria-label="Adjacent pages">{pager}</nav><footer><span>zmd · Markdown, understood.</span><a href="https://rishikanthc.com/">rishikanthc.com</a></footer></main>
<aside class="toc"><p class="nav-label">On this page</p><nav aria-label="On this page">{toc_links}</nav><div class="built-with"><span class="mini-mark">z</span><p>This page is Markdown,<br>rendered by zmd.</p><a href="exports.html">Explore the exporters</a></div></aside></div>
</body></html>'''
        (out / f'{slug}.html').write_text(page)
        search.append({'title': label, 'url': f'{slug}.html', 'text': text(fragment)})
    (out / 'search.json').write_text(json.dumps(search))
    revision = run('git', 'rev-parse', 'HEAD').decode().strip()
    (out / 'build-info.json').write_text(json.dumps({'commit': revision, 'version': version}) + '\n')
    (out / '.nojekyll').touch()
    (out / 'sitemap.xml').write_text('<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">' + ''.join(f'<url><loc>{args.url}{"" if slug == "index" else slug + ".html"}</loc></url>' for slug, *_ in PAGES) + '</urlset>')
    print(f'Built {len(PAGES)} pages and {len(PAGES) * len(FORMATS)} exports in {out}')


if __name__ == '__main__':
    main()
