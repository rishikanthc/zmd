#!/usr/bin/env python3
"""Check that parser options apply to both fragments and resolved exports."""
import subprocess
import sys

binary = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zmd"
source = "## Title {#custom}\n\n[[page]]\n\n~~strike~~\n"


def render(*args):
    return subprocess.run(
        [binary, *args], input=source, text=True, capture_output=True, check=True
    ).stdout


gfm = render()
assert "{#custom}" in gfm and "[[page]]" in gfm and "<del>strike</del>" in gfm
extensions = render("--all")
assert 'id="custom"' in extensions and 'data-target="page"' in extensions
export = render("--to", "html")
assert 'id="custom"' in export and 'href="page.html"' in export

for args in [("--commonmark",), ("--commonmark", "--to", "html"),
             ("--to", "html", "--commonmark")]:
    output = render(*args)
    assert "{#custom}" in output and "[[page]]" in output and "~~strike~~" in output, args

for args in [("--all",), ("--all", "--to", "html")]:
    output = render(*args, "--commonmark")
    assert "[[page]]" in output and "~~strike~~" in output, args

output = render("--to", "html", "--commonmark", "--wikilinks")
assert 'href="page.html"' in output and "~~strike~~" in output and "{#custom}" in output
print("CLI syntax options: passed")
