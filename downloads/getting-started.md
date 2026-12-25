---
title: "Getting started"
author: Rishikanth Chandrasekaran
---

Install the command-line tool, convert a document, then choose the integration that fits your application.

## Install

On macOS or Linux, install from the Homebrew tap:

```sh
brew install rishikanthc/tap/zmd
zmd --version
```

This installs the `zmd` executable, `libzmd.a`, and the C headers. Release archives are also available from [GitHub Releases](https://github.com/rishikanthc/zmd/releases).

## Convert your first document

Create a small Markdown file:

```sh
printf '# Hello from zmd\n\nOne source, many formats.\n' > hello.md
zmd hello.md
```

Without `--to`, zmd prints an HTML fragment using the GFM parser. With `--to`, it builds a resolved document using the all-extensions preset and runs an exporter. Syntax flags also apply to exports: use `--to html --commonmark` for CommonMark syntax, or choose individual extension flags in the library API:

```sh
zmd --to html hello.md > hello.html
zmd --to docx hello.md > hello.docx
zmd --to epub hello.md > hello.epub
```

::: note
DOCX and EPUB output is binary. Redirect it to a file instead of printing it to your terminal.
:::

## Build from source

The CI and release workflows use Zig 0.17.1. The package declares a minimum of `0.17.0-dev.2264+230c63650`; use the CI version for a reproducible starting point.

```sh
git clone https://github.com/rishikanthc/zmd.git
cd zmd
zig build
zig build test
```

The build writes the command-line tool to `zig-out/bin/zmd`, the library to `zig-out/lib/`, and headers to `zig-out/include/`.

`zig build -Dtemplates=false` excludes the template engine and PCRE2 from the static library. The command-line tool still includes its template command.

## Use from Zig

Add the package, then import its public module in your build:

```sh
zig fetch --save git+https://github.com/rishikanthc/zmd
```

```zig
const zmd = b.dependency("zmd", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zmd", zmd.module("zmd"));
```

For an application release, pin the dependency to a specific tag or commit rather than following the default branch.

## Use from C

Include `zmd.h` and link `libzmd.a` with your application's C runtime. A minimal document lifecycle looks like this:

```c
ZmdDoc *doc = zmd_doc_new(ZMD_OPT_GFM);
if (!doc) return;
if (zmd_doc_set_text(doc, text, len) == ZMD_OK) {
    char *html = zmd_doc_render_html(doc, NULL);
    if (html) zmd_free(html);
}
zmd_doc_free(doc);
```

The header documents the available types and functions. Keep ownership explicit: free rendered strings with `zmd_free` and documents with `zmd_doc_free`.

## Use from Swift

The Swift wrapper currently references a locally built XCFramework. Build it before running the package:

```sh
scripts/make-xcframework.sh
swift build
swift test
```

See the [Swift examples in the repository](https://github.com/rishikanthc/zmd/tree/main/Sources/Zmd) for editing, resolved documents, templates, and canvases. A prebuilt Swift package distribution is not currently part of the installation flow.

## Explore the other workflows

[Markdown canvases](https://rishikanthc.com/apps/zmd/canvas.html) store card content and layout in a single
Markdown file, with conversion to and from JSON Canvas. [Templates](https://rishikanthc.com/apps/zmd/templates.html)
generate Markdown from data before parsing, editing, or exporting it. Both
guides include downloadable inputs and examples you can run with the CLI.
