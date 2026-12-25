#!/usr/bin/env python3
"""Validate generated links and exports before publishing the docs bundle."""
import json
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
        self.feed(path.read_text())

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            assert attrs['id'] not in self.ids, f'Duplicate ID: {attrs["id"]}'
            self.ids.add(attrs['id'])
        for key in ('href', 'src'):
            if key in attrs:
                self.links.append(attrs[key])


pages = {path: Page(path) for path in root.glob('*.html')}
assert len(pages) >= 8, 'Missing documentation pages'
for path, page in pages.items():
    for link in page.links:
        url = urlsplit(link)
        if url.scheme or url.netloc:
            continue
        target = (path.parent / unquote(url.path)).resolve() if url.path else path
        assert target.is_relative_to(root), f'Link escapes output: {link}'
        assert target.exists(), f'{path.name}: missing {link}'
        if url.fragment and target in pages:
            assert unquote(url.fragment) in pages[target].ids, f'{path.name}: missing anchor {link}'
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
assert 'zmd' in json.loads((root / 'search.json').read_text())[0]['text']
print(f'Validated {len(pages)} pages, internal links, custom hook, search index, and export structures.')
