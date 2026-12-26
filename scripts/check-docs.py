#!/usr/bin/env python3
"""Validate generated links and exports before publishing the docs bundle."""
import json
import re
import subprocess
import sys
import zipfile
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

root = Path(sys.argv[1] if len(sys.argv) > 1 else 'dist/docs').resolve()


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.links = []
        self.ids = set()
        self.meta = {}
        self.canonical = None
        self.markdown = None
        self.feed(path.read_text())

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'meta':
            self.meta[attrs.get('name', attrs.get('property'))] = attrs.get('content')
        if tag == 'link' and attrs.get('rel') == 'canonical':
            assert self.canonical is None, 'Multiple canonical URLs'
            self.canonical = attrs['href']
        if tag == 'link' and attrs.get('type') == 'text/markdown':
            self.markdown = attrs['href']
        if 'id' in attrs:
            assert attrs['id'] not in self.ids, f'Duplicate ID: {attrs["id"]}'
            self.ids.add(attrs['id'])
        for key in ('href', 'src'):
            if key in attrs:
                self.links.append(attrs[key])


pages = {path: Page(path) for path in root.glob('*.html')}
required = {'index', 'getting-started', 'parsing', 'canvas', 'templates', 'exports',
            'customization', 'compatibility', 'template-divergences', 'exporter-api', 'internals'}
assert {path.stem for path in pages} == required, 'Missing or stale documentation pages'
for slug in required:
    for suffix in ('.html', '.docx', '.epub', '.tex', '.typ', '.json', '.md'):
        assert (root / 'downloads' / (slug + suffix)).is_file(), f'Missing export: {slug}{suffix}'
descriptions = set()
titles = set()
canonicals = set()
for path, page in pages.items():
    markup = path.read_text()
    title = re.search(r'<title>(.*?)</title>', markup)[1]
    assert title and title not in titles, f'Missing or duplicate title: {path}'
    titles.add(title)
    description = page.meta.get('description')
    assert description and description not in descriptions, f'Missing or duplicate summary: {path}'
    descriptions.add(description)
    assert page.canonical and page.canonical.startswith('https://'), f'Missing HTTPS canonical: {path}'
    assert page.canonical not in canonicals, f'Duplicate canonical: {path}'
    canonicals.add(page.canonical)
    assert page.meta.get('og:url') == page.canonical, f'Inconsistent sharing URL: {path}'
    assert page.meta.get('og:description') == description == page.meta.get('twitter:description')
    assert page.markdown == 'downloads/' + path.stem + '.md', f'Missing Markdown alternate: {path}'
    structured = json.loads(re.search(r'<script type="application/ld\+json">(.*?)</script>', markup, re.S)[1])
    assert structured['@type'] == 'TechArticle' and structured['url'] == page.canonical
    assert structured['description'] == description and structured['mainEntityOfPage'] == page.canonical
    assert structured['about']['codeRepository'] == 'https://github.com/rishikanthc/zmd'
    for link in page.links:
        url = urlsplit(link)
        if url.scheme or url.netloc:
            continue
        target = (path.parent / unquote(url.path)).resolve() if url.path else path
        assert target.is_relative_to(root), f'Link escapes output: {link}'
        assert target.exists(), f'{path.name}: missing {link}'
        if url.fragment and target in pages:
            assert unquote(url.fragment) in pages[target].ids, f'{path.name}: missing anchor {link}'
sitemap = ET.parse(root / 'sitemap.xml')
locations = [node.text for node in sitemap.findall('.//{http://www.sitemaps.org/schemas/sitemap/0.9}loc')]
assert len(locations) == len(canonicals) and set(locations) == canonicals, 'Sitemap does not match canonical pages'
for path in (root / 'downloads').iterdir():
    assert path.stat().st_size > 0, f'Empty export: {path}'
    if path.suffix == '.json':
        json.loads(path.read_text())
    if path.suffix in ('.epub', '.docx'):
        with zipfile.ZipFile(path) as archive:
            assert archive.testzip() is None, f'Invalid ZIP: {path}'
            if path.suffix == '.epub':
                assert archive.read('mimetype') == b'application/epub+zip'
                assert 'META-INF/container.xml' in archive.namelist()
                package = next(name for name in archive.namelist() if name.endswith('.opf'))
                metadata = ET.fromstring(archive.read(package))
                title = metadata.find('.//{http://purl.org/dc/elements/1.1/}title')
                assert title is not None and title.text and title.text != 'Untitled', f'Missing title: {path}'
            else:
                assert 'word/document.xml' in archive.namelist()
            for name in archive.namelist():
                if name.endswith(('.xml', '.xhtml', '.opf', '.ncx')):
                    ET.fromstring(archive.read(name))
assert '<aside class="doc-note"' in (root / 'customization.html').read_text(), 'Custom HTML hook not used'
assert '<aside class="doc-note"' not in (root / 'downloads/customization.html').read_text(), 'Default export unexpectedly customized'

# The downloadable examples are executable documentation, not hand-written output.
cli = Path(__file__).resolve().parents[1] / 'zig-out/bin/zmd'
examples = root / 'examples'
original = json.loads((examples / 'project.canvas').read_text())
roundtrip = json.loads(subprocess.check_output([cli, 'canvas', 'to-canvas', examples / 'project.md']))
assert roundtrip == original, 'Canvas example lost data during conversion'
subprocess.run([cli, 'template', 'validate', examples / 'report.template.md'], check=True, capture_output=True)
report = (examples / 'report.md').read_text().strip()
assert report == '# RELEASE CHECKLIST\n\n- Run tests\n- Review exports\n- Publish documentation', 'Incorrect template example output'
assert '<li>Review exports</li>' in (examples / 'report.html').read_text(), 'Missing rendered template output'
for slug in ('canvas', 'templates'):
    assert '](examples/' not in (root / 'downloads' / f'{slug}.md').read_text(), 'Non-portable example link'
assert 'href="template-divergences.html"' in (root / 'templates.html').read_text(), 'Missing compatibility reference'
print(f'Validated {len(pages)} pages, search metadata, sitemap, internal links, exports, canvas round trip, and template example.')
