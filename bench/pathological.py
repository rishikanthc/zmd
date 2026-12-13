#!/usr/bin/env python3
"""Pathological-input timing: does a parser stay linear and not crash?

  bench/pathological.py PROGRAM [ARGS...]

Each case is generated at increasing sizes; a linear parser's time grows ~10x
per 10x input. Prints seconds, or TIMEOUT / CRASH(signal).
"""
import subprocess, sys, time

CASES = {
    "nested brackets   [[[a]]]": lambda n: "[" * n + "a" + "]" * n,
    "unclosed brackets [a [a  ": lambda n: "[a " * n,
    "unclosed emph     *a *a  ": lambda n: "*a " * n,
    "unclosed strong   **a    ": lambda n: "**a " * n,
    "emph closers      a* a*  ": lambda n: "a* " * n,
    "mixed delims      *_*_   ": lambda n: "*_" * n + "a",
    "nested emph       ***a***": lambda n: "*" * n + "a" + "*" * n,
    "backtick runs     `a``a` ": lambda n: "".join("`" * (i % 50 + 1) + "a" for i in range(n // 25)),
    "link openers      [a](   ": lambda n: "[a](" * n,
    "nested quotes     >>>>   ": lambda n: ">" * n + " a\n",
    "nested lists      - - -  ": lambda n: "".join("  " * i + "- a\n" for i in range(min(n, 5000))),
    "many table cols   |a|a|  ": lambda n: "|a" * n + "|\n" + "|-" * n + "|\n" + "|a" * n + "|\n",
    "underscores       a_a_   ": lambda n: "a_ " * n,
    "unclosed attrs    <a b=\"x": lambda n: '<a b="x ' * n,
    "unclosed comments <!--   ": lambda n: "<!-- " * n,
    "html in tables    |<a b= ": lambda n: "|a|\n|-|\n" + "|<a b='x|\n" * n,
    "email-ish         a@a@a@ ": lambda n: "a@" * n,
    "deep quote+list   > - > -": lambda n: "> - " * min(n, 20000) + "a\n",
}
SIZES = [1_000, 10_000, 100_000]


def run(prog, data):
    t = time.perf_counter()
    try:
        p = subprocess.run(prog, input=data.encode(), capture_output=True, timeout=20)
    except subprocess.TimeoutExpired:
        return "TIMEOUT"
    dt = time.perf_counter() - t
    if p.returncode < 0:
        return f"CRASH({-p.returncode})"
    if p.returncode != 0:
        return f"EXIT({p.returncode})"
    return f"{dt:.3f}s"


def main():
    prog = sys.argv[1:]
    print(f"{'case':30s}" + "".join(f"{f'n={n:,}':>14s}" for n in SIZES))
    for name, gen in CASES.items():
        row = [run(prog, gen(n)) for n in SIZES]
        print(f"{name:30s}" + "".join(f"{r:>14s}" for r in row), flush=True)


if __name__ == "__main__":
    main()
