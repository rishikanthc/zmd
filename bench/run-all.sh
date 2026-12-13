#!/bin/sh
# Reproduce every number in README.md: conformance, hostile inputs, throughput.
#   bench/run-all.sh [MD4C_SRC_DIR]   (default: the md4c package zig fetched)
set -eu
cd "$(dirname "$0")/.."
zig build -Doptimize=ReleaseFast
zig build tools
MD4C=${1:-$(ls -d zig-pkg/N-V-__8AABchEAAlECji* | head -1)}
T=$MD4C/test
[ -d bench/corpus ] || python3 -I bench/make_corpus.py --md4c-dir "$MD4C"

echo "== CommonMark / GFM conformance"
printf "%-28s %-18s %s\n" spec zmd md4c
for s in spec spec-tables spec-strikethrough spec-tasklists spec-latex-math spec-wiki-links spec-permissive-autolinks; do
  if [ "$s" = spec ]; then zo=--commonmark; else zo=--all; fi
  printf "%-28s %-18s %s\n" "$s" \
    "$(python3 -I bench/spec_test.py "$T/$s.txt" zig-out/bin/zmd $zo)" \
    "$(python3 -I bench/spec_test.py "$T/$s.txt" zig-out/bin/md4c-md2html --github --flatex-math --fwiki-links)"
done

echo; echo "== Pathological inputs (zmd)"
python3 -I bench/pathological.py zig-out/bin/zmd --all

echo; echo "== Throughput"
zig-out/bin/zmd-bench bench/corpus/*.md
