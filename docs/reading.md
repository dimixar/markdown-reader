# Reading Markdown on macOS

[Overview](../README.md) · [Large files](#large-files-and-recovery) · [Quick Look](#quick-look) · [Tables](#tables) · [Diagrams and equations](#diagrams-and-equations) · [Supported Markdown](#supported-markdown)

## Open and navigate

Open a local Markdown file with **⌘O**, drop it on a reader window, or use **Open With → Markdown Reader** in Finder. Opening a readable document again brings its window forward without reloading it. A link to another heading in that document uses the same window.

| In the app | Action |
| --- | --- |
| **⌘O** | Open one or more Markdown documents |
| **⌘R** | Reload from disk and start at the top |
| **⌘+** / **⌘−** | Change text size, or zoom an expanded graphic |
| **⌘0** | Restore the default text size, or fit an expanded graphic |
| **⇧⌘T** | Switch tables between the reading column and the full window width |
| **⌘W** | Close the current window |

The app follows internal heading links, relative links to Markdown documents, HTTP and HTTPS links, and email links. Web and email links open in their system handlers. Other local files and executable links are not launched. **Quick Look follows internal headings only.**

For a heading such as `## Getting Started`, link to `#getting-started`. Repeated headings get suffixes like `-1` and `-2`. Simple inline links contribute their label, not their destination, and paired emphasis markers are ignored. Complex or ambiguous markup can produce an anchor based on the source text instead.

## Large files and recovery

The scroll bar initially covers the first part of a long file. It grows when the background scan finishes. Long runs of blank lines or link definitions can delay the first readable paragraph. **Looking for readable content…** means the reader is still searching, not that the file is empty.

A jump to a later heading waits for the index. A new heading request replaces it; scrolling the document yourself can cancel it. If a target can't be found, a brief notice distinguishes a missing heading from one unavailable in a limited preview.

- **Rich preview stopped:** the reader keeps up to 1,000,000 block fragments. A long paragraph, table or code block can count as several fragments. The rest of the file isn't shown.
- **Index warnings:** text can still be readable after the reader runs out of space for heading links (100,000 anchors or 16 MiB of keys), reference definitions (25,000 or 8 MiB of labels and destinations) or ordinary code fences (200,000 records for copying and highlighting).
- **File changed or couldn't be read:** once the file is available, press **⌘R** or open it again. The app retries a failed read in the existing window, including any heading requested on reopen. For edits to a still-readable document, use **⌘R**. In Finder, dismiss and reopen the preview.

## Quick Look

After [installing the app](../README.md#install-for-finder-previews), select a Markdown file in Finder and press **Space**. Previewing a document and choosing which app opens it on double-click are separate macOS settings.

**If Space shows plain text or an older version:**

1. Open the copy of Markdown Reader in **Applications** once. Check **System Settings → General → Login Items & Extensions → Quick Look** and make sure Markdown Reader Preview is enabled.
2. Look for another Markdown previewer or a second copy of this app. Xcode can register builds under DerivedData as well as the installed copy. Inspect the registered extension paths without changing any settings:

   ```sh
   pluginkit -m -A -D -v -i local.markdownreader.app.preview
   ```

3. Quit obsolete builds, keep the intended app in Applications, then dismiss and reopen the preview. If you're building with a development identity, use the same team for both targets.

**If double-click opens the wrong app:** select a file in Finder, choose **Get Info → Open with**, select the intended app and use **Change All…** if you want to change the default for that type. You can use the same steps to restore your previous editor. Registering a new app can affect how macOS handles previously unclaimed extensions.

The [two default-reader commands](../README.md#file-associations) do not target plain text (`.txt`), MDX (`.mdx`), R Markdown (`.rmd`) or Quarto (`.qmd`).

## Tables

![A dark-mode observing schedule with centered times, wrapped notes and right-aligned durations](images/tables-dark.png)

Open [A night at the observatory](../Examples/Tables.md). The **Field notes** column contains longer sentences than the other columns. Narrow it and watch the row height follow the tallest cell.

1. Click **↔** at the right of the header to unlock the dividers. Resizing is off by default.
2. Drag a highlighted divider. If the columns can't shrink any further, scroll horizontally within the table.
3. Double-click a divider to restore automatic widths, or click **↔** again to lock the current proportions.

Only one table is unlocked at a time. Widths survive scrolling and text zoom in that document, but not a reload or close. For a wide table, **View → Use Full Width for Tables** uses spare window space without stretching paragraphs.

Use a matching number of columns in the header and separator. Escape a literal pipe as `\|`. A row too long for a 4 KiB fragment can appear as source rather than shifting part of a cell into another column. Tables with more than 128 columns fall back to text.

## Diagrams and equations

Open [Diagrams and equations](../Examples/Graphics.md) for a flowchart, a sequence diagram, a quadratic formula and a matrix inverse. The source for a simple diagram looks like this:

````markdown
```mermaid
flowchart LR
    A[Markdown] --> B[Layout] --> C[Page]
```
````

Use `$x^2$` for single-line inline math in paragraphs, headings, lists, quotes and callouts. Each fragment can render up to 16 formulas, each with at most 1,024 UTF-8 bytes between the dollar signs. Recognized formulas beyond these limits stay as TeX. Escape a literal dollar sign as `\$`. Math isn't rendered inside links, images, inline code, front matter or code blocks.

In tables, keep each formula in one cell. A fragment with more than 32 cells or more than eight eligible formulas skips math rendering for that fragment. Even smaller fragments have a 2 MiB bitmap budget, so some formulas may remain text.

For display math, put `$$` delimiters on their own lines, use a single line such as `$$x^2$$`, or use a `math` or `latex` fence.

```markdown
For a right triangle with legs $a$ and $b$, the hypotenuse is:

$$
c = \sqrt{a^2 + b^2}
$$
```

Click the **diagonal arrows** in the upper-right corner of a diagram, display equation or local image. For inline math, click the formula itself.

| In the expanded view | Action |
| --- | --- |
| Wheel or pinch | Zoom around the pointer |
| Left-click and drag | Pan the graphic |
| Double-click | Fit and center the graphic |
| **Esc** or **×** | Return to your reading position |

Zoom ranges from 0.25× to 8× the fit size. In the app, native diagrams and equations can be rerendered at higher resolution after zooming, subject to a 4,096-pixel side and 4-million-pixel cap. Fine details may still soften at high zoom; local images and Quick Look use the original preview raster. Diagram links aren't interactive. The renderer does not execute scripts or invoke a TeX installation.

## Supported Markdown

Use UTF-8 Markdown. Headings, paragraphs, emphasis, inline code, ordinary lists, quotes, pipe tables and inline or reference links are supported. Reference links can resolve later as the reader finds their definitions. Complex nesting and footnotes may differ from GitHub. Raw HTML isn't rendered as a web page.

- **Lists and quotes:** A blank line and one indented line of prose can stay in a list item when the next matching item confirms the structure in the same fragment. Ambiguous indentation can appear as code. A blank quoted line (`>`) ends the preceding paragraph; repeat `>` to keep the next line in the quote.
- **Callouts:** Start a quote with `> [!NOTE]` on its own line. TIP, IMPORTANT, WARNING and CAUTION work too.
- **Front matter:** A simple `---` block at the very start is shown literally, not parsed as YAML. Start with an unindented `key: value` on the first nonblank line (ASCII letters, digits, `_` or `-` in the key). Close with `---` within 64 lines after the opener and 4 KiB total. An unindented line starting with an ASCII letter and containing no colon makes the block ordinary Markdown instead.
- **Graphics:** Use a complete `mermaid` fence for diagrams. Keep diagrams within 32 KiB and 256 lines, and display equations within 8 KiB and 128 lines. Native rendering supports a subset of Mermaid.js and LaTeX. Unsupported, complex or oversized input can appear as source.

### Code and selection

Select text within a rendered fragment or one table cell. Long paragraphs can split across fragments, interrupting inline formatting. Ordinary code fragments hold up to 40 lines and 4,096 bytes. A closed fence that fits in one fragment can receive syntax highlighting when tagged with Swift, Python, JavaScript, TypeScript, JSON, Bash, C or C++. Unsupported or complex code stays plain.

Click the **two-sheet icon** (tooltip: **Copy entire code block**) on any fragment of an ordinary fence. It copies the full original body without the fence lines, preserving spaces and line endings, including a final newline if present. An unclosed fence can be copied through the actual end of the file.

Copy is disabled until the whole body is indexed, if a preview limit cuts it short, if its index record is unavailable or if the body exceeds 8 MiB. Invalid UTF-8 is rejected when you click. A copy error alone doesn't reload the document.

### Local images

In the app, put an image such as `![Schedule](images/tables-dark.png)` in a single-line paragraph of its own. Use a PNG or JPEG in the document folder or a subfolder. Inline images mixed with prose, reference-style images and destinations with titles aren't loaded. Quick Look shows text instead of loading local images.

Absolute paths, parent traversal, symlinks, remote URLs and cloud placeholders aren't supported. Files are limited to 16 MiB, 8,192 pixels per side and 20 million source pixels. Additional decoder limits apply. If the file can't be loaded, the alternative text stays selectable. If a missing image becomes available, scrolling well away and back can trigger a retry after a short delay. The reader doesn't poll for changes; use **⌘R** to reload.

[Back to the overview](../README.md) · [Proposed roadmap](roadmap.md)
