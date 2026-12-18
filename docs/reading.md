# Reading Markdown on macOS

[Overview](../README.md) · [Quick Look](#quick-look) · [Tables](#tables) · [Diagrams and equations](#diagrams-and-equations) · [Supported Markdown](#supported-markdown)

## Open and navigate

Open a local Markdown file with **⌘O**, drop it on a reader window, or use **Open With → Markdown Reader** in Finder. Opening the same document again brings its window forward. A link to another heading in that document takes you there in the existing window.

| In the app | Action |
| --- | --- |
| **⌘O** | Open one or more Markdown documents |
| **⌘R** | Read the file again after editing it elsewhere |
| **⌘+** / **⌘−** | Increase or decrease text size |
| **⌘0** | Restore the default text size |
| **⇧⌘T** | Switch tables between the reading column and the full window width |
| **⌘W** | Close the current window |

The app follows internal heading links, relative links to Markdown documents, HTTP and HTTPS links, and email links. Web and email links open in their system handlers. Other local files and executable links are not launched. **Quick Look follows internal headings only.**

For a long document, the scroll bar initially represents just the first part of the file. It grows when indexing finishes. A jump to a later heading may wait for that index; you don't need to scroll there first.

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

## Diagrams and equations

Open [Diagrams and equations](../Examples/Graphics.md) for a flowchart, a sequence diagram, a quadratic formula and a matrix inverse. The source for a simple diagram looks like this:

````markdown
```mermaid
flowchart LR
    A[Markdown] --> B[Layout] --> C[Page]
```
````

Use single dollar signs for single-line inline math in paragraphs, headings, lists, quotes and callouts. Each eligible table fragment can render up to eight formulas in at most 32 cells, within a 2 MiB rendering budget; otherwise formulas remain text. Inline math is not rendered inside links, images or inline code, or in front matter or code blocks. Escaped dollars stay literal; oversized or excess formulas remain text. For a display equation, put `$$` delimiters on their own lines or use a `math` or `latex` code fence.

```markdown
For a right triangle with legs $a$ and $b$, the hypotenuse is:

$$
c = \sqrt{a^2 + b^2}
$$
```

Click the **diagonal arrows** in the upper-right corner of a diagram or display equation. For inline math, click the formula itself.

| In the expanded view | Action |
| --- | --- |
| Wheel or pinch | Zoom around the pointer |
| Left-click and drag | Pan the graphic |
| Double-click | Fit and center the graphic |
| **Esc** or **×** | Return to your reading position |

Zoom ranges from 0.25× to 8× the fit size. In the app, native diagrams and equations can be rerendered at higher resolution after zooming, subject to a 4,096-pixel side and 4-million-pixel cap. Fine details may still soften at high zoom; local images and Quick Look use the original preview raster. Diagram links aren't interactive. The renderer does not execute scripts or invoke a TeX installation.

## Supported Markdown

- **Text:** UTF-8 documents with headings, paragraphs, emphasis, inline code, ordinary lists, block quotes, fenced code, simple pipe tables and inline or reference links. Common GitHub quote callouts (NOTE, TIP, IMPORTANT, WARNING and CAUTION) are recognized on their own first line. Initial `---` front matter is shown literally when its first nonblank line starts with a simple unindented `key: value` mapping (key characters are ASCII letters, digits, `_` or `-`) and a closing `---` appears within 4 KiB and 64 lines after the opener; otherwise it is treated as Markdown. Complex nesting and footnotes may differ from GitHub. Raw HTML is not rendered as a web page.
- **Code:** Explicitly tagged, complete, single-fragment ordinary fences can be highlighted for Swift, Python, JavaScript, TypeScript, JSON, Bash, C and C++. Highlighting is limited to 40 lines and 4,096 bytes; unsupported or complex input falls back to plain text. **Copy Code** copies the entire raw body across continued fragments, including its trailing newline. It is disabled while incomplete, when metadata is unavailable or above 8 MiB; malformed UTF-8 is rejected on click.
- **Selection and files:** Select within a rendered fragment or a single table cell. Very long paragraphs can split across fragments, interrupting inline formatting. The reader reads a bounded prefix and later ranges on demand; index and metadata caps can limit preview or navigation. If the file changes or becomes unreadable during reading, reopen it; use **⌘R** to reload after editing.
- **Local images:** The app renders standalone PNG and JPEG image references using paths relative to the document folder (including subfolders). Absolute paths, parent traversal, symlinks, remote URLs and unsupported or unsafe files are not loaded; they remain text. Files are limited to 16 MiB, 8,192 pixels per side and 20 million source pixels, with additional decoder limits. Quick Look leaves images as text.
- **Graphics:** Native Mermaid and math support is a subset of Mermaid.js and LaTeX. Unsupported or oversized blocks can appear as source. Use a complete fence and keep diagrams within 32 KiB and 256 lines, and display equations within 8 KiB and 128 lines. Additional complexity and image-size limits apply.

[Back to the overview](../README.md)
