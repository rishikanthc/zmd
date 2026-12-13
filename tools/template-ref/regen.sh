#!/usr/bin/env bash
# Rebuild the reference, re-record the corpus from knap's own tests, and
# regenerate the golden outputs and fuzz goldens (all committed; generators are seeded).
# usage: KNAP_SRC=path/to/knap tools/template-ref/regen.sh [scratch-dir]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
ref="${1:-/tmp/knap-ref}"
"$here/setup.sh" "$ref"
rm -f /tmp/knap-corpus.jsonl
(cd "$ref" && KNAP_RECORD=/tmp/knap-corpus.jsonl npx vitest run >/dev/null 2>&1 || true)
# Some reference tests may fail; what they recorded is still valid. An empty
# recording is not: keep the committed corpus.
[ -s /tmp/knap-corpus.jsonl ] || { echo "no corpus recorded" >&2; exit 1; }
sort -u /tmp/knap-corpus.jsonl > "$root/tests/template/corpus.jsonl"
TZ=UTC node "$here/gen-golden.mjs" "$root/tests/template/corpus.jsonl" "$root/tests/template/golden.jsonl" "$ref"
TZ=UTC node "$here/gen-fuzz.mjs" "$root/tests/template/corpus.jsonl" "$root/tests/template/fuzz-golden.jsonl" "$ref" "${FUZZ_COUNT:-2500}"
TZ=UTC node "$here/gen-filter-fuzz.mjs" "$root/tests/template/corpus.jsonl" "$root/tests/template/filters-fuzz-golden.jsonl" "$ref"
