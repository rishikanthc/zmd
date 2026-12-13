#!/usr/bin/env python3
"""Generate the benchmark corpora into bench/corpus/ (git-ignored).

  real-docs.md   Homebrew's docs (73 real-world files), if installed
  spec.md        the CommonMark spec (shipped with md4c) - edge-case heavy
  notes.md       synthetic notes: short notes, tasks, links, code
  prose.md       long paragraphs with light markup
  inline.md      dense inline markup (emphasis, links, code spans)
  mixed.md       a mixed-construct sample, repeated
  local.md       up to 4 MB of *.md files under DIR (pass --local DIR; never committed)

Usage: bench/make_corpus.py [--md4c-dir DIR] [--local DIR]
"""
import argparse, glob, os, random

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "corpus")
TARGET = 1 << 20  # ~1 MiB per synthetic corpus

WORDS = ("the of and a to in is you that it he was for on are as with his they "
         "at be this have from or one had by word but not what all were we when "
         "your can said there use an each which she do how their if will up other "
         "about out many then them these so some her would make like him into time "
         "has look two more write go see number no way could people my than first "
         "water been call who oil its now find long down day did get come made may "
         "part parser markdown note idea draft review meeting project latency").split()


def words(r, n):
    return " ".join(r.choice(WORDS) for _ in range(n))


def fill(gen, seed):
    r = random.Random(seed)
    out = []
    size = 0
    while size < TARGET:
        s = gen(r)
        out.append(s)
        size += len(s)
    return "".join(out)


def note(r):
    t = [f"# {words(r, 3).title()}\n\n"]
    for _ in range(r.randint(1, 4)):
        k = r.random()
        if k < 0.35:
            t.append(f"{words(r, r.randint(8, 30))} [[{words(r, 2)}]] and "
                     f"*{words(r, 2)}* with `{r.choice(WORDS)}()`.\n{words(r, 12)}.\n\n")
        elif k < 0.55:
            for _ in range(r.randint(2, 6)):
                box = r.choice(["[ ]", "[x]"])
                t.append(f"- {box} {words(r, r.randint(3, 9))}\n")
            t.append("\n")
        elif k < 0.7:
            t.append(f"## {words(r, 2).title()}\n\n")
            for i in range(r.randint(2, 5)):
                t.append(f"{i + 1}. {words(r, 6)} **{words(r, 1)}**\n")
                if r.random() < 0.3:
                    t.append(f"   - {words(r, 5)}\n")
            t.append("\n")
        elif k < 0.8:
            t.append(f"```python\ndef {r.choice(WORDS)}(x):\n    return x * {r.randint(1, 9)}\n```\n\n")
        elif k < 0.9:
            t.append(f"> {words(r, 15)}\n> {words(r, 10)}\n\n")
        else:
            t.append(f"See [{words(r, 2)}](https://example.com/{r.choice(WORDS)}) "
                     f"or <https://{r.choice(WORDS)}.org>.\n\n")
    return "".join(t)


def prose(r):
    return " ".join(
        (f"*{w}*" if r.random() < 0.02 else w)
        for w in words(r, r.randint(60, 160)).split()
    ) + ".\n\n"


def inline(r):
    parts = []
    for _ in range(r.randint(10, 30)):
        k = r.random()
        w = words(r, r.randint(1, 3))
        if k < 0.2:
            parts.append(f"*{w}*")
        elif k < 0.35:
            parts.append(f"**{w}**")
        elif k < 0.5:
            parts.append(f"`{w}`")
        elif k < 0.6:
            parts.append(f"[{w}](https://x.io/{r.randint(0, 999)})")
        elif k < 0.65:
            parts.append(f"~~{w}~~")
        elif k < 0.7:
            parts.append(f"***{w}*** \\* _{w}_")
        else:
            parts.append(w)
    return " ".join(parts) + "\n\n"


MIXED = """# Heading One

A paragraph with **bold**, _italic_, `code`, ~~strike~~ and a
[link](https://example.com) plus an <https://auto.link>.

## Lists

- item one with **emphasis**
- item two
  - nested a
  - nested b
- item three

> A blockquote with `inline code`
> continued on a second line.

```zig
const x: u32 = 42;
pub fn main() void {}
```

| Col A | Col B | Col C |
| :---- | :---: | ----: |
| 1     | 2     | 3     |
| four  | five  | six   |

Another paragraph of plain prose to add some bulk to the document so the
throughput number reflects realistic mixed content rather than one block.

"""


def write(name, text):
    path = os.path.join(OUT, name)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"  {name:14s} {len(text.encode()):>9,d} bytes")


def cat(paths, cap=None):
    out, size = [], 0
    for p in sorted(paths):
        try:
            s = open(p, encoding="utf-8").read()
        except (UnicodeDecodeError, OSError):
            continue
        out.append(s if s.endswith("\n") else s + "\n")
        out.append("\n")
        size += len(s)
        if cap and size > cap:
            break
    return "".join(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--md4c-dir", help="md4c source dir (for test/spec.txt)")
    ap.add_argument("--local", metavar="DIR", help="also build local.md from the *.md files under DIR")
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    print(f"writing corpora to {OUT}")

    docs = glob.glob("/opt/homebrew/docs/*.md")
    if docs:
        write("real-docs.md", cat(docs))
    if a.md4c_dir:
        write("spec.md", open(os.path.join(a.md4c_dir, "test", "spec.txt"), encoding="utf-8").read())
    write("notes.md", fill(note, 1))
    write("prose.md", fill(prose, 2))
    write("inline.md", fill(inline, 3))
    write("mixed.md", MIXED * (TARGET // len(MIXED) + 1))
    if a.local:
        root = os.path.abspath(os.path.expanduser(a.local))
        paths = [p for p in glob.glob(os.path.join(root, "**", "*.md"), recursive=True)
                 if "/node_modules/" not in p and "/.build/" not in p and not p.startswith(os.path.dirname(HERE) + os.sep)]
        write("local.md", cat(paths, cap=4 << 20))


if __name__ == "__main__":
    main()
