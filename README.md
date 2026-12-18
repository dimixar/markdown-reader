# Markdown Reader

A native, read-only Markdown viewer for macOS. Press **Space** in Finder to preview a file, or open it in a window to follow links, resize tables and explore diagrams without losing your place.

**macOS 27+** · **Swift + AppKit** · **Offline rendering**

[Getting started](#getting-started) · [Reader guide](docs/reading.md) · [Examples](#try-it) · [Development](docs/development.md)

![Markdown Reader in light mode showing a Mermaid flowchart, inline math and the quadratic formula](docs/images/graphics-light.png)

## Getting started

To build from source, use **Xcode 27** on macOS 27 or later. From the project root:

```sh
make run
```

The first build needs network access to fetch two pinned Swift packages. Once the app opens, press **⌘O** or drag in a Markdown file. Reading a local document needs no browser engine, JavaScript runtime or network service.

### Install for Finder previews

```sh
make package
open -R 'dist/Markdown Reader.app'
```

Quit the running app, move the selected app to **Applications** and launch that copy once. In Finder, select a Markdown file and press **Space**. You can keep your editor as the default opener.

The local package is ad-hoc signed, **not notarized**. Packaging checks the build and creates a versioned ZIP alongside the app. It won't overwrite an existing app or same-version ZIP in `dist/`. See [packaging details](docs/development.md#local-packaging) and [Quick Look troubleshooting](docs/reading.md#quick-look).

## Try it

| Open in Markdown Reader | Try this |
| --- | --- |
| [Diagrams and equations](Examples/Graphics.md) | Expand the flowchart with the diagonal arrows. Scroll to zoom, drag to pan, then press **Esc**. Click an inline formula to inspect it too. |
| [Tables](Examples/Tables.md) | Click **↔** in the header, then drag a divider. Each cell wraps independently. Double-click a divider to reset. |
| [Rendering architecture](docs/development.md#how-a-document-reaches-the-screen) | Follow the document from its source bytes to the visible page in a Mermaid diagram. |

Use **⌘+** and **⌘−** to change text size, **⌘0** to reset, **⇧⌘T** to widen tables independently of the text column and **⌘R** to reload from disk. Use **Copy Code** beside an ordinary fenced code block to copy its entire source body, including its trailing newline. Copy is unavailable until the complete block is available, or if it exceeds 8 MiB or cannot be indexed; malformed UTF-8 is rejected when copied.

## File associations

Choose **Markdown Reader → Make Default Markdown Reader…** for `.md` and `.markdown`. The separate **Make Default for Additional Markdown Extensions…** command covers `.mdown`, `.mkd`, `.mkdn`, `.mdwn`, `.mdtxt` and `.mdtext`. Both actions ask for confirmation. Neither is required for Quick Look.

## Streaming

The reader opens a bounded prefix first, then reads file ranges on demand and lays out the visible area with a buffer on either side. A background scan builds a bounded index of blocks, headings and reference links, so you can jump across a long document without typesetting every page. Ordinary content is split into bounded fragments; diagrams and equations render separately with placeholders while you read.

These limits do not guarantee constant total memory. Index caps can stop rich preview or omit metadata in exceptionally large documents; if the source changes while being read, reopen or reload it. The reader supports a practical subset of Markdown, Mermaid and LaTeX math, not full GitHub Flavored Markdown. It recognizes common GitHub-style quote callouts and displays bounded initial front matter literally. Inline math also works in headings, lists, quotes, callouts and bounded small tables, but not inside links, images or inline code. Explicitly tagged, complete ordinary code fences can receive syntax highlighting for Swift, Python, JavaScript, TypeScript, JSON, Bash, C and C++; unsupported or complex cases remain plain text.

In the app, standalone local PNG and JPEG images can render from safe document-relative paths; unsupported images remain text. Quick Look does not load local images. The reader doesn't edit files or run embedded HTML. See [syntax and limits](docs/reading.md#supported-markdown).

## Tests

Run `make check` to build both targets, run the regression suite, lint the property lists and verify the app signature, embedded extension and math resources. The [development guide](docs/development.md) explains the test coverage and what to check manually in Finder.

## Acknowledgments

[MermaidDiagrams](https://github.com/Graphite-Note/MermaidDiagrams) renders diagrams and [SwiftMath](https://github.com/mgriebling/SwiftMath) typesets equations using Latin Modern Math. See [third-party notices](ThirdPartyNotices.txt) for dependency credits and license terms.
