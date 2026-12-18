# Proposed roadmap

[Markdown Reader](../README.md) · [Reader guide](reading.md) · [Development](development.md)

**Navigation comes first.** Markdown Reader can jump to a linked heading in a large manual. Without a link, finding a particular setting, browsing the sections and returning to the paragraph you left are harder. Improving those tasks would help readers across Markdown dialects.

Phases D–G are proposals for discussion, not scheduled releases. The [reader guide](reading.md) describes current behavior. Performance risks below are estimates, not measurements.

## D — Navigation

The app has no document-wide Find, heading outline or Back/Forward history. A shared way to jump to a source offset could support all three without keeping offscreen text views alive.

| Proposed app feature | Priority | Performance risk | First step |
| --- | --- | --- | --- |
| Find in Markdown (⌘F, ⌘G, ⇧⌘G) | Critical | Medium | Search source on demand in cancellable chunks. Keep a small set of matches and show source context when a match isn't visible in the preview. |
| Heading outline | Critical | Low–medium | Build a keyboard-accessible picker from indexed blocks. Load titles as needed and indicate when the outline is incomplete. |
| Back and Forward | High | Low | Keep a short history of deliberate jumps per window, not every scroll movement. |

Source search could find `retry_timeout` in code or a link destination. Matching a rendered phrase across formatting marks is a separate, more expensive problem.

## E — Reading and extraction

- **Keep your place.** Reload currently starts at the top. Try restoring the nearest heading and relative position, allowing for edits to the file.
- **Copy useful units.** Selection stays within a fragment or table cell. Copy Code already handles whole ordinary fences. Add bounded actions for a section as Markdown, a table row or column, and the original Mermaid or LaTeX source. Cross-paragraph selection is a separate step: it must survive scrolling and reflow.
- **Keep wide tables aligned.** Column widths carry across fragments, but horizontal scrolling does not. Scrolling down from column 11 can bring column 1 back into view. Synchronize horizontal position first, then consider a pinned header and accessible column labels.

These are high priorities. Position restoration and bounded copy actions look low risk; continuous selection and table synchronization need closer scrolling and memory checks.

## F — Markdown compatibility

Prioritize cases that change what readers reach or understand:

- Treat HTML comments as inert so a commented heading or link definition cannot redirect navigation. Keep malformed input readable. Consider native disclosure for `<details>` and `<summary>`, plus limited `<kbd>` and `<br>` styling.
- Add jumps to footnotes and back. Consider explicit local wiki links such as `[[Document]]` and `[[Document#Section]]` without scanning folders.
- Extend standalone local images to titles and references such as `![Chart](chart.png "Results")` and `![Chart][figure]`, retaining the same path and decoding checks.
- Investigate quoted code fences that lack highlighting or Copy Code, and inline formatting interrupted at 4 KiB fragment boundaries. Preserving nested context is the costliest parsing change here; start with narrow examples.

## G — Technical content and accessibility

Build on keyboard navigation from phase D with semantic heading levels, table header associations and keyboard controls for column resizing and graphic panning. Explore `\(...\)` and `\[...\]` alongside existing dollar-delimited math, and bounded highlighting for SQL, YAML and diff. Keep source readable when syntax is ambiguous or exceeds a limit.

## Constraints for every phase

- Keep the reader native, read-only and offline. No WebView, executable HTML, JavaScript, new dependencies, remote image downloads or external TeX installation. Quick Look should continue to avoid local image reads and follow only same-document heading links.
- Keep file reads, graphic resolution and memory use bounded. Avoid whole-document layout, persistent caches and background indexing services.
- Benchmark each phase separately with the [20 MB and 200 MB Field Guides](../Benchmarks/README.md#large-file-fixtures) in both hosts. Compare startup, indexing, scrolling, jumps and peak memory with the feature idle and in use. Keep the **arm64 app including Quick Look within 23 MiB**.
