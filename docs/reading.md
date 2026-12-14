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

Use single dollar signs for inline math in a paragraph. For a display equation, put `$$` delimiters on their own lines or use a `math` or `latex` code fence.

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

The graphic is a rendered image, so fine details may soften at high zoom. Diagram links aren't interactive. The renderer does not execute scripts or invoke a TeX installation.

## Supported Markdown

- **Text:** UTF-8 documents with headings, paragraphs, emphasis, inline code, ordinary lists, block quotes, fenced code, simple pipe tables and inline or reference links. Complex nesting and footnotes may differ from GitHub. Raw HTML is not rendered as a web page. Embedded images appear as text.
- **Selection:** Select within a rendered fragment or a single table cell. Very long paragraphs can split across fragments, interrupting inline formatting. The reader doesn't watch for changes on disk; use **⌘R**.
- **Graphics:** Native Mermaid and math support is a subset of Mermaid.js and LaTeX. Unsupported or oversized blocks can appear as source. Use a complete fence and keep diagrams within 32 KiB and 256 lines, and display equations within 8 KiB and 128 lines. Additional complexity and image-size limits apply.

[Back to the overview](../README.md)
