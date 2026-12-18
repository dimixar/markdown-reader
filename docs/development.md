# Building and testing Markdown Reader

[Overview](../README.md) · [Reader guide](reading.md) · [Rendering pipeline](#how-a-document-reaches-the-screen) · [Verification](#verification) · [Packaging](#local-packaging)

## Build from source

Use macOS 27 or later with the full Xcode 27 toolchain. Check `xcodebuild -version` if multiple Xcode installations are available. Run these commands from the directory containing the [Makefile](../Makefile).

| Command | Result |
| --- | --- |
| `make build` | Build the Release app with its embedded Quick Look extension |
| `make run` | Build and launch that copy of the app |
| `make test` | Build and run the standalone Swift regression executable |
| `make check` | Run the tests and verify property lists, signatures, extension executable and math resources |
| `make package` | Run the checks and produce a locally signed app and ZIP in `dist/` |

For debugging, open `Markdown Reader.xcodeproj` and run the **Markdown Reader** scheme on **My Mac**. The first build fetches Swift package dependencies. Both targets use the versions in [Package.resolved](../Markdown%20Reader.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved). Keep that file alongside the project; don't include DerivedData, local package checkouts or packaged apps in source control.

## How a document reaches the screen

The app and the sandboxed preview extension instantiate the same `ReaderView`. The app owns document windows and external link handling. The extension supplies a view to Finder and cancels work when the preview disappears.

```mermaid
flowchart TD
    A[App window] --> R[ReaderView]
    Q[Quick Look] --> R
    R --> S[Read bounded file ranges]
    S --> P[Scan first blocks]
    P --> I[Index remaining blocks and links]
    P --> V[Choose visible blocks and neighbors]
    I --> V
    V --> T[Prepare text and tables]
    V --> G[Render diagrams and math]
    T --> L[Update page and preserve position]
    G --> L
```

### Index and seek

The file-backed scanner in [MarkdownSource](../Shared/MarkdownSource.swift) reads bounded ranges on demand and records block ranges, headings and reference definitions, subject to index and metadata limits. [ReaderView](../Shared/ReaderView.swift) starts with at most 96 block descriptors, then continues scanning on a lower-priority task. The first viewport doesn't wait for the full index. When the index arrives, the reader keeps measurements from the initial range and retries pending heading jumps. If the file changes or becomes unreadable, the reader invalidates the source rather than mixing generations.

[BlockLayout](../Shared/BlockLayout.swift) stores estimated and measured heights in a Fenwick tree. The top of block *k* is the sum of all earlier heights. The tree lets the reader find a block by vertical offset or update a height in logarithmic time. The visible range includes at least one adjacent block on each available side, plus a 35% viewport buffer and up to one more viewport in the direction of travel.

### Prepare and display

[BlockParser](../Shared/BlockParser.swift) converts Markdown into styled spans near the viewport. Ordinary fragments have a 4 KiB budget; code also has a 40-line budget. Complete diagrams and display equations have [separate limits](reading.md#supported-markdown).

[BlockPreparation](../Shared/BlockPreparation.swift) prepares ordinary fragments in batches of up to eight, with code and tables handled individually. Detached TextKit stacks measure code and table cells before the main thread adopts them. [TableView](../Shared/TableView.swift) draws cells directly and creates a selectable text view on demand. Column proportions are keyed by the original header offset, not the lifetime of a particular view.

[GraphicPipeline](../Shared/GraphicPipeline.swift) schedules native graphics on a serial worker shared by readers in the same process. Local image validation and decoding are also performed off the main thread; AppKit view updates and adoption happen on main. [GraphicRenderer](../Shared/GraphicRenderer.swift) finishes drawing into a bitmap before returning it. The adaptive shared bitmap cache has a 128 MiB combined budget, including a 48 MiB native subset. Separate live bitmap pins have their own bounds of 48 MiB native and 32 MiB local; those pins and temporary renders are not covered by the cache budget, so it is not a total-memory ceiling. App-only native preview upgrades are bounded by 4,096 pixels per side and 4 million pixels; Quick Look and local images retain the base raster.

A worker may finish after a scroll, resize or reload. The reader rechecks the current demand before installing results. It captures the scroll anchor **when applying the change**, not when starting work. If the top cuts through a placeholder that is about to shrink, a stable visible block below it can anchor the page instead.

## Verification

```sh
make check
```

Look for `Reader tests passed` and a successful exit. The tests use AppKit offscreen in a macOS graphical session. The standalone executable is built next to the SwiftMath resource bundle in `.artifacts/DerivedData/Build/Products/Release/`.

| Regression suite | What it exercises |
| --- | --- |
| [Scanner](../Tests/ScannerTests.swift) | UTF-8 boundaries, fences, headings, definitions and graphics detection |
| [Reader](../Tests/ReaderTests.swift) | Height lookup, scrolling, links, a large generated document and preview-controller lifecycle |
| [Tables](../Tests/TableTests.swift) | Cell layout, wrapping, widths and resize interactions |
| [Graphic integration](../Tests/GraphicIntegrationTests.swift) | Native rendering, source fallback, anchoring and reloads |
| [Graphic controls](../Tests/GraphicViewTests.swift) | Zoom, pan, fit, dismissal and wheel-event isolation |

The large-document timings describe an offscreen test, not cold launch or Finder latency. Automated tests don't select the system default reader or exercise Finder's Spacebar interface.

### Manual checks

1. Open [Graphics.md](../Examples/Graphics.md) in both appearances. Expand the diagram and an inline equation, zoom, drag and dismiss. Check that the paragraph beneath the graphic stays in place.
2. Open [Tables.md](../Examples/Tables.md). Resize a column, scroll away and back, then double-click a divider to reset. Toggle full width with **⇧⌘T**.
3. Try a long document. Jump to a distant heading, reverse scroll direction and reload while graphics are still appearing. Check for persistent gaps or content from the previous load.
4. Install the packaged app, select an example in Finder and press **Space**. Verify that internal links work, then dismiss the preview and open another file. If Finder shows another renderer, check [extension registration](reading.md#quick-look).

## Local packaging

[Scripts/package.sh](../Scripts/package.sh) moves the built app out of DerivedData to avoid leaving another copy of the app there. It retains Latin Modern Math, its metrics and license files in both hosts, strips symbols, signs the extension before the app and runs the tests against the reduced font bundle. The script refuses to overwrite an existing destination.

```sh
make package
open -R 'dist/Markdown Reader.app'
```

The outputs are `dist/Markdown Reader.app` and a versioned ZIP. Quit any running build before moving the app to Applications. If packaging stops after moving the product, inspect `.artifacts/package-release/` before trying again.

**These are local development artifacts.** Ad-hoc signing verifies integrity on disk; it is not Developer ID signing or Apple notarization. Publishing source and distributing a downloadable macOS binary are separate decisions. Review the [third-party notices](../ThirdPartyNotices.txt) and bundled font licenses when changing dependencies or packaging.
