#!/usr/bin/env bash
# Build the TypeScript reference (knap) in a scratch copy and add corpus recording.
# usage: KNAP_SRC=path/to/knap tools/template-ref/setup.sh [scratch-dir]   (default /tmp/knap-ref)
#   KNAP_SRC is a checkout of https://github.com/obsidianmd/knap (the goldens were
#   recorded from 0.6.0). It is copied, never modified.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="${KNAP_SRC:?set KNAP_SRC to a knap checkout}"
dst="${1:-/tmp/knap-ref}"
rm -rf "$dst"; mkdir -p "$dst"
cp -R "$src/." "$dst/"
cp "$here/record.ts" "$dst/src/record.ts"
cd "$dst"
npm install --ignore-scripts --no-audit --no-fund >/dev/null
python3 - <<'PY'
def patch(path, old, new, prefix=""):
    s = open(path).read()
    assert old in s, (path, old)
    open(path, "w").write(prefix + s.replace(old, new, 1))
patch("src/tokenizer.ts", "export function tokenize(input: string): TokenizerResult {",
      "import { record } from './record';\nexport function tokenize(input: string): TokenizerResult {\n\trecord('tokenize', { input });")
patch("src/parser.ts", "export function parse(input: string, options: ParseOptions = {}): ParserResult {",
      "import { record } from './record';\nexport function parse(input: string, options: ParseOptions = {}): ParserResult {\n\trecord('parse', { input, options });")
patch("src/engine.ts", "\t\tconst limits = { ...options.limits, ...renderOptions.limits };",
      "\t\tconst limits = { ...options.limits, ...renderOptions.limits };\n\t\trecord('render', { template, variables: input.variables, options: renderOptions, hasResolver: !!input.resolveVariable, engineFilters: Object.keys(filters).length, allowRegex: options.allowRegex });",
      "import { record } from './record';\n")
PY
npx tsup >/dev/null 2>&1
echo "reference ready in $dst"
