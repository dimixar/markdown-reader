# Markdown Reader

A native, read-only Markdown viewer for macOS. Press **Space** in Finder to preview a file, or open it in a window to follow links, resize tables and explore diagrams without losing your place.

**macOS 27+** · **Swift + AppKit** · **Offline rendering**

[Getting started](#getting-started) · [Reader guide](docs/reading.md) · [Examples](#try-it) · [Development](docs/development.md) · [Proposed roadmap](docs/roadmap.md)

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
| [20 MB and 200 MB Field Guides](Benchmarks/README.md#large-file-fixtures) | Run `bash Scripts/benchmark.sh --extract` from the project root. Open a printed `.md` path with **⌘O** to try a long document without running benchmarks. |

In the app, **⌘+**, **⌘−** and **⌘0** adjust or reset text size. With a graphic expanded, they zoom or fit the graphic instead. Use **⇧⌘T** to widen tables independently of the text column and **⌘R** to reload from disk.

Click the **two-sheet icon** beside ordinary fenced code to copy the entire body, not just the visible fragment. The [reader guide](docs/reading.md#code-and-selection) explains when Copy is available.

## File associations

Choose **Markdown Reader → Make Default Markdown Reader…** for `.md` and `.markdown`. The separate **Make Default for Additional Markdown Extensions…** command covers `.mdown`, `.mkd`, `.mkdn`, `.mdwn`, `.mdtxt` and `.mdtext`. Both actions ask for confirmation. Neither is required for Quick Look.

## Streaming

The reader scans in bounded batches to find the first readable content, then lays out the visible page before preparing nearby text and graphics. A background index lets you jump across a long document without typesetting every page. A jump to a later heading may wait for indexing. A scroll gesture in the document cancels a pending jump.

[File and index limits](docs/reading.md#large-files-and-recovery) can shorten the preview or leave some links unresolved. They aren't a ceiling on total memory. If the app reports a read failure, press **⌘R** or open the file again to retry in the same window.

## Markdown support

The reader supports a practical subset of Markdown, Mermaid and LaTeX math, not full GitHub Flavored Markdown. It recognizes common quote callouts, shows simple initial front matter literally and can highlight short, tagged code fences. Inline equations work in prose, headings, lists, quotes, callouts and small table fragments.

The app can display standalone PNG and JPEG images from safe document-relative paths. Quick Look shows alternative text instead. Neither host executes embedded HTML or scripts. See [syntax and limits](docs/reading.md#supported-markdown).

## Tests

Run `make check` to build both targets, run the regression suite, lint the property lists and verify the app signature, embedded extension and math resources. The [development guide](docs/development.md) explains the test coverage and what to check manually in Finder. The [large-file and image benchmarks](Benchmarks/README.md) run separately.

## Acknowledgments

[MermaidDiagrams](https://github.com/Graphite-Note/MermaidDiagrams) renders diagrams and [SwiftMath](https://github.com/mgriebling/SwiftMath) typesets equations using Latin Modern Math. See [third-party notices](ThirdPartyNotices.txt) for dependency credits and license terms.
