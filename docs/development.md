# Building and testing Markdown Reader

[Overview](../README.md) · [Reader guide](reading.md) · [Rendering pipeline](#how-a-document-reaches-the-screen) · [Verification](#verification) · [Packaging](#local-packaging) · [Proposed roadmap](roadmap.md)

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
    P --> V[Prioritize visible blocks]
    I --> V
    V --> T[Prepare text and tables]
    V --> G[Render diagrams and math]
    V --> B[Decode local images in the app]
    B --> L[Update page and preserve position]
    T --> L
    G --> L
```

### Index and seek

[SourceFile](../Shared/SourceFile.swift) reads ranges from an open regular file and checks its signature around reads. This detects ordinary changes, not every path replacement. A failed document read clears that generation. [Reopening](../App/ReaderWindowController.swift) retries a failed app window with the requested heading; a duplicate open of a readable file doesn't reload it. Copy errors and index warnings don't mark the document as failed.

[ReaderView](../Shared/ReaderView.swift) asks the [scanner](../Shared/MarkdownSource.swift) for up to 96 initial block descriptors. The opening scan uses a 128 KiB batch and, for a short visible prefix, at most one more, with up to 64 KiB of lookahead per read. If the first batch finds no blocks before its budget runs out, a lower-priority task takes over. It continues in 512 KiB batches until content or EOF, preserving earlier definitions. Long runs of blanks or definitions can therefore delay load completion; discovery shows a notice after 150 ms.

Once the first viewport is prepared, any remaining scan runs in the background. It publishes **once**, at EOF or the [block limit](reading.md#large-files-and-recovery), keeping earlier measurements. Only EOF sets `isIndexComplete`. Late definitions invalidate affected text and reference-dependent math. A heading outside the opening index waits for publication; a newer request replaces it and live scrolling cancels it. A missing target gets temporary feedback without removing persistent limit warnings.

[BlockLayout](../Shared/BlockLayout.swift) stores estimated and measured heights in a Fenwick tree. The top of block *k* is the sum of earlier heights. Finding a block by vertical offset or updating a height takes logarithmic time. First paint and fast scrolling prioritize visible content. Normal prefetch targets a 35% viewport buffer on either side, at least one available neighbor per side and up to another viewport in the direction of travel.

### Prepare and display

[BlockParser](../Shared/BlockParser.swift) converts Markdown into styled spans near the viewport. Ordinary fragments have a 4 KiB budget; code also has a 40-line budget. The scanner follows long fence delimiters across windows and preserves oversized table rows as literal fragments. [Copy](../Shared/CodeCopy.swift) reads the indexed body directly, not the displayed text. [Highlighting](../Shared/CodeHighlighting.swift) requires a closed, single-fragment fence. [Inline math](../Shared/InlineMath.swift) protects recognized TeX from Markdown formatting even when it runs out of render slots. See the [syntax and limits](reading.md#supported-markdown).

[BlockPreparation](../Shared/BlockPreparation.swift) prepares ordinary fragments in batches of up to eight, with code and tables handled individually. Detached TextKit stacks measure code and table cells before the main thread adopts them. [TableView](../Shared/TableView.swift) draws cells directly and creates a selectable text view on demand. Column proportions are keyed by the original header offset, not the lifetime of a particular view.

[GraphicPipeline](../Shared/GraphicPipeline.swift) schedules native graphics on a serial worker shared by readers in the same process. [GraphicRenderer](../Shared/GraphicRenderer.swift) finishes drawing into a bitmap before returning it. In the app, [local image validation and decoding](../Shared/LocalImages.swift) run on a separate worker. For each cached missing-file result, the reader allows one retry when the image block is remounted in view after a 250 ms cooldown. Rejected paths don't get this retry. Quick Look never requests local images.

The shared [bitmap cache](../Shared/GraphicCache.swift) holds up to 512 entries and 128 MiB combined, including at most 48 MiB of native graphics. Memory pressure can clear the cache while displayed images remain pinned. Live pins have separate limits of 48 MiB native and 32 MiB local. These costs can overlap; neither the cache nor pin budgets cap total process memory. App-only native preview upgrades are bounded by 4,096 pixels per side and 4 million pixels. Local images and Quick Look retain the base raster.

A worker may finish after a scroll, resize or reload. The reader rechecks the current demand before installing results. It captures the scroll anchor **when applying the change**, not when starting work. If the top cuts through a placeholder that is about to shrink, a stable visible block below it can anchor the page instead.

## Verification

```sh
make check
```

Look for `Reader tests passed` and a successful exit. The tests use AppKit offscreen in a macOS graphical session. The standalone executable is built next to the SwiftMath resource bundle in `.artifacts/DerivedData/Build/Products/Release/`.

| Regression suite | What it exercises |
| --- | --- |
| [Scanner](../Tests/ScannerTests.swift), [file access](../Tests/SourceFileTests.swift), [structure](../Tests/StructureTests.swift) | UTF-8 and scan boundaries, long fences, limits, file changes, lists, callouts and front matter |
| [Reader](../Tests/ReaderTests.swift), [viewport](../Tests/ViewportTests.swift) | Large generated file, discovery, linked headings, queued jumps, failed reads, retry decisions and preview cancellation |
| [Code](../Tests/CodeTests.swift), [feature integration](../Tests/FeatureIntegrationTests.swift) | Highlighting, source fidelity and whole-fence copying with a substitute clipboard |
| [Tables](../Tests/TableTests.swift), [table math](../Tests/TableMathTests.swift), [table integration](../Tests/TableMathIntegrationTests.swift) | Wrapping, resizing, interaction, equation fallback and scroll anchoring |
| [Inline math](../Tests/InlineMathTests.swift), [graphic integration](../Tests/GraphicIntegrationTests.swift) | Formula recognition, literal TeX, native rendering and reloads |
| [Graphic controls](../Tests/GraphicViewTests.swift), [zoom](../Tests/ZoomTests.swift) | Pan, fit, dismissal, wheel isolation and higher-resolution rendering |
| [Local images](../Tests/LocalImageTests.swift), [image integration](../Tests/ImageIntegrationTests.swift) | Path and decoder limits, missing-file retries, cache pressure and Quick Look fallback |

Automated tests don't select the system default reader or exercise Finder's Spacebar interface. The offscreen benchmarks run separately from `make check`. They don't measure cold launch, Finder latency or displayed frames.

- **[Large files](../Benchmarks/README.md#large-file-fixtures):** `bash Scripts/benchmark.sh 7` extracts the included 20 MB and 200 MB Field Guides as needed and runs both reader hosts. For manual reading only, run `bash Scripts/benchmark.sh --extract` instead.
- **[Image cache](../Benchmarks/README.md#local-image-cache-diagnostic-opt-in):** after the Release build, `bash Scripts/benchmark-c.sh 3` generates a Markdown document and PNGs for two app readers.

Extracted guides, generated images and results stay under `.artifacts/`, outside the packaged app. Preparing new files can warm the file cache.

### Manual checks

1. Open [Graphics.md](../Examples/Graphics.md) in both appearances. Expand the diagram and an inline equation, zoom, drag and dismiss. Check that the paragraph beneath the graphic stays in place.
2. Open [Tables.md](../Examples/Tables.md). Resize a column, scroll away and back, then double-click a divider to reset. Toggle full width with **⇧⌘T**.
3. In a long document, try a distant heading while indexing, then repeat and scroll before the jump resolves. Reload during rendering. Check for stale jumps, gaps or content from the previous load.
4. Install the packaged app, select an example in Finder and press **Space**. Verify that internal links work, then dismiss the preview and open another file. If Finder shows another renderer, check [extension registration](reading.md#quick-look).

## Local packaging

[Scripts/package.sh](../Scripts/package.sh) moves the built app out of DerivedData to avoid leaving another copy of the app there. It retains Latin Modern Math, its metrics and license files in both hosts, strips symbols, signs the extension before the app and runs the tests against the reduced font bundle. The script refuses to overwrite an existing destination.

```sh
make package
open -R 'dist/Markdown Reader.app'
```

The outputs are `dist/Markdown Reader.app` and a versioned ZIP. Quit any running build before moving the app to Applications. If packaging stops after moving the product, inspect `.artifacts/package-release/` before trying again.

**These are local development artifacts.** Ad-hoc signing verifies integrity on disk; it is not Developer ID signing or Apple notarization. Publishing source and distributing a downloadable macOS binary are separate decisions. Review the [third-party notices](../ThirdPartyNotices.txt) and bundled font licenses when changing dependencies or packaging.
