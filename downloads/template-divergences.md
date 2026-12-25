---
title: "Intentional divergences from knap (TypeScript)"
author: Rishikanth Chandrasekaran
---

The port targets knap's *language behaviour* (the portable fixtures in `tests/template/render.json`
and the recorded corpus), not JavaScript engine quirks. Each entry says what differs and why.

| Area | knap (JS) | zmd (Zig) | Why |
| --- | --- | --- | --- |
| String length / slicing / truncation | UTF-16 code units | Unicode code points | Natural for UTF-8 strings; avoids splitting surrogate pairs |
| Render limits (`maxOutputLength`, `maxValueLength`) | UTF-16 length | byte length | Cheap and deterministic |
| Lowercasing for `contains`, similarity hints | Unicode `toLowerCase` | ASCII case folding | No Unicode case tables in Zig std |
| Dates | dayjs, host timezone and locale | UTC, English names | Deterministic output |
| Regex | JavaScript `RegExp` | vendored PCRE2, JS patterns translated (`text_regex.zig`) | No regex in Zig std |
| Async filters and resolvers | `Promise`-based | synchronous callbacks | Zig has no event loop requirement here |
| Object/array `==` | JavaScript reference equality | same (identity), but distinct empty arrays may compare equal | Allocation detail |
| Variables passed to `render` | mutated by `{% set %}` | copied first | Caller data stays untouched |

## Filter-level notes (from the port)

| Filter(s) | Difference | Why |
| --- | --- | --- |
| `length`, `slice` (string), `reverse` (string) | Count/reverse by Unicode code point. The reference turns an emoji into lone surrogates when reversing. | Strings are UTF-8; code points are the natural unit |
| `map` | A string-literal expression such as `x => "<${x}>"` inserts the item literally; the reference runs it through JS `String.replace`, so `$&`/`$$` inside an item would be interpreted | JS replacement-pattern quirk |
| `footnote` | Footnote ids lowercase ASCII only | No Unicode case tables in Zig std |
| `fragment_link` | Uses a local PCRE2-based `strip_md`: `\w` is ASCII, `\s` is PCRE's Unicode whitespace, `.`/`^`/`$` use `\r`/`\n` only as line ends | Regex dialect |
| `hard_break` | Only `\r` and `\n` start a line (not U+2028/U+2029) | Regex dialect |
| `table` | Inputs that make the reference throw a JS exception (null rows, non-array rows after an array first row) emit the "Could not parse value as JSON table data" warning and return the input unchanged | Reconstructed from the source; no reference test or fuzz case exercises it |
| `link` | On an array of objects each object's entries are joined with `,`, as in the reference | Kept for parity |
| Regex-taking filters | PCRE2 syntax (a superset of JavaScript's for common patterns); no `lastIndex` state | Vendored engine |
| `replace`, `split` | Regexes are translated from JavaScript to PCRE2 (`text_regex.zig`: ASCII `\w \d \s \b`, JS line terminators). An astral character is one code point, so empty matches and `split('')` never fall inside a surrogate pair | Code-point strings |
| `safe_name` | The 245-character cut counts code points | Code-point strings |
| `truncate` | Approximate grapheme segmentation (combining marks, ZWJ emoji, flags, Hangul, variation selectors) instead of `Intl.Segmenter` | No ICU in Zig std |
| `upper`, `lower`, `capitalize`, `title` | Case tables for ASCII, Latin-1/Extended, Greek, Cyrillic, Armenian (plus ß→SS, ligatures, final sigma); other scripts unchanged | No Unicode tables in Zig std |
| Regex error messages | V8 wording for common mistakes (`Unterminated group`, `Nothing to repeat`, …); rarer errors use PCRE2's text | Different engine |
| `date` | UTC and English only. Formats lacking year/day fill from the real current UTC date, as dayjs does. Tokens `z`, `zzz`, `gggg` fail with `unsupported date format token` (the reference throws a minifier-dependent TypeError because those dayjs plugins are not loaded) | Deterministic output |
| `calc`, `number_format` | `pow` via libc; `toFixed` is exact big-integer arithmetic (`1.005` → `1.00`) | Matches V8 |
