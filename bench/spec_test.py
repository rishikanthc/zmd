#!/usr/bin/env python3
"""CommonMark/GFM spec conformance runner.

  bench/spec_test.py SPEC.txt PROGRAM [ARGS...]    -> pass count, per-section table with -v

PROGRAM reads markdown on stdin and writes HTML on stdout. Output is compared
after md4c's normalizer (bench/normalize.py), the same way md4c and cmark do.
"""
import os, re, subprocess, sys
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from normalize import normalize_html  # noqa: E402

FENCE = "`" * 32


def examples(path):
    section, state, md, html, out = "", 0, [], [], []
    for line in open(path, encoding="utf-8"):
        if state == 0:
            m = re.match(r"^#{1,6} (.*)", line)
            if m:
                section = m.group(1).strip()
            if line.startswith(FENCE + " example"):
                state, md, html = 1, [], []
        elif state == 1:
            if line.strip() == ".":
                state = 2
            else:
                md.append(line)
        elif state == 2:
            if line.strip() == ".":
                state = 3  # md4c extension specs: a trailing flags section
            elif line.startswith(FENCE):
                out.append((section, "".join(md).replace("→", "\t"), "".join(html).replace("→", "\t")))
                state = 0
            else:
                html.append(line)
        elif state == 3 and line.startswith(FENCE):
            out.append((section, "".join(md).replace("→", "\t"), "".join(html).replace("→", "\t")))
            state = 0
    return out


def main():
    verbose = "-v" in sys.argv
    show = "--failures" in sys.argv
    args = [a for a in sys.argv[1:] if a not in ("-v", "--failures")]
    spec, prog = args[0], args[1:]
    per = defaultdict(lambda: [0, 0])
    passed = 0
    exs = examples(spec)
    for num, (section, md, want) in enumerate(exs, 1):
        try:
            got = subprocess.run(prog, input=md.encode(), capture_output=True, timeout=10).stdout.decode("utf-8", "replace")
            ok = normalize_html(got) == normalize_html(want)
        except Exception:
            ok = False
        per[section][1] += 1
        if ok:
            per[section][0] += 1
            passed += 1
        elif show and "HTML" not in section:
            print(f"--- #{num} [{section}]\n{md!r}\n  want: {want!r}\n  got:  {got!r}")
    if verbose:
        for s, (p, t) in per.items():
            print(f"  {s:45s} {p:4d}/{t:<4d}")
    print(f"{passed}/{len(exs)} ({100.0 * passed / max(len(exs), 1):.1f}%)")


if __name__ == "__main__":
    main()
