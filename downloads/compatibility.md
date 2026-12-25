---
title: "Compatibility and limits"
author: Rishikanth Chandrasekaran
---

Choose the dialect your application requires, and test representative documents before switching parsers. Markdown extensions are not uniformly implemented across engines.

## CommonMark

The repository's published conformance result is 652/652 examples for CommonMark 0.31.2. This is a reported result, not a promise that every extension behaves identically to another engine.

## Extension differences

The README records these deliberate differences from the md4c extension fixtures:

- Table pipes inside code spans follow zmd's GitHub-oriented behavior.
- Bare-link boundaries differ in some permissive-autolink cases.
- A `$$` line is treated as a display math block.
- Wiki-link labels are not parsed for inline formatting.

Use the [README conformance table](https://github.com/rishikanthc/zmd#benchmarks) for the reported per-suite counts and benchmark methodology.

## Integration limits

- Offsets are UTF-8 bytes. Convert them explicitly for UTF-16 APIs.
- Link titles are recovered from source rather than stored directly in the AST.
- Reference-label case folding covers Latin, Greek, and Cyrillic.
- Some edits require a full parse; nested containers limit incremental scope.
- The Swift package requires a local XCFramework build. The iOS slices have build checks but are not described as tested in a shipping iOS app.

## Export limits

Not every Markdown construct has an equivalent in every format. Exporters return warnings for limitations; applications should inspect them. Math may require a rendering callback or an external compilation toolchain. HTML-specific widgets do not become interactive in DOCX or EPUB.

This website's downloads demonstrate the generated files, but do not certify identical layout across every word processor or e-reader.

## Security and untrusted input

Parser correctness and output safety are separate concerns. Decide whether your application permits raw HTML, external resources, custom URL schemes, or executable widgets. Apply sanitization and resource restrictions where the application needs them.

## Report a problem

[Open an issue](https://github.com/rishikanthc/zmd/issues) with a minimal Markdown input, the dialect and version, the expected result, and the actual output. For incremental-edit problems, include the original text and edit offsets as well.
