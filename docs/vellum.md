# Vellum

Vellum is the PDF viewer inside Leaf. It is a Swift library for macOS that depends only on
Apple frameworks (AppKit, CoreGraphics, CoreText, QuartzCore, IOSurface, ImageIO). Its sources
are in `Sources/Vellum`, its tests in `Tests/VellumTests`, and a command-line benchmark and check
tool in `Sources/VellumBench` (`vellum-bench`).

## What it does

- Parses PDF pages with CoreGraphics (`CGPDFDocument`) and renders them off the main thread
  into IOSurfaces. The view only changes a page's image by an atomic swap to a complete new
  image, so pages are never blank or half drawn while they update.
- Dark mode: light pages are shown with their lightness inverted and their hues kept. Pages that
  are already dark, such as dark slides, are left as they are.
- Extracts text with glyph positions from content streams (ToUnicode CMaps, font encodings, and
  glyph names, including the built-in encodings of Type 1 fonts). It has its own Type 1 font
  reader. Selection, copy and double-click-to-source use this text.
- Reads links (internal destinations and URIs).
- Reading mode: each column of a two-column page becomes a page of its own, a title band or wide
  figure spanning both columns stays whole, pages with three or more columns are kept whole, and
  blank pages are dropped.
- Live updates: one page can be replaced with a new PDF page, or with a display list from Leaf's
  live engine, where only the changed lines are redrawn (format in
  [page-display-list-v1.md](page-display-list-v1.md)).

Vellum is built for PDFs produced by TeX (pdfTeX, LuaTeX, XeTeX), including beamer and TikZ
output. It does not handle forms, annotations other than links, encrypted documents, or
editing. Other PDFs are drawn by CoreGraphics, but text extraction and reading mode are only
tuned for TeX output.

## Main types

| Type | Role |
|---|---|
| `VellumView` | The `NSView`: scrolling, zoom, dark mode, reading mode, selection, links, live updates. |
| `VellumDocument` | The pages of a PDF (`init?(url:)`, `init?(data:)`); `changedPages(in:)` compares two versions by page fingerprints. |
| `SourcePage` | One page, from a PDF or a display list: `geometry`, `text`, `links`, `isLight`. |
| `DisplayPage` | What is shown: a source page and its crop (a whole page, or a column in reading mode). |
| `Renderer` | Renders a `DisplayPage` to an image, light or dark, in whole or as a tile; usable without a view. |
| `ReadingLayout` | `displayPages(_:)`: the reading-mode pages of a document. |
| `PageText` | Glyphs, lines and their strings; hit testing and word ranges. |
| `PageLink` | A link's rectangle and its target (page and position, or URL). |
| `DisplayList`, `FontTable` | The live engine's page format and its fonts. |

`VellumView` reports through callbacks: `onSourceClick` (a double-click or ⌘-click, with the
word and, for display-list pages, the source file and line), `onSelection`, `onSelectionRect`
and `onVisiblePages`.

## Using it in another app

Vellum is a target of Leaf's Swift package. To use it from another app, Leaf's `Package.swift`
needs a library product for it:

```swift
.library(name: "Vellum", targets: ["Vellum"]),
```

Then add the package as a dependency and use the view:

```swift
import AppKit
import Vellum

final class ViewerController: NSViewController {
    private let pdfView = VellumView(frame: .zero)

    override func loadView() { view = pdfView }

    func show(_ url: URL) {
        pdfView.dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        pdfView.onSourceClick = { click in
            print("page \(click.page), word \(click.word ?? "-")")
        }
        // keepPosition: false starts at the top; true (when the file was rebuilt) keeps the place.
        pdfView.load(url: url, keepPosition: false)
    }
}
```

Other calls: `zoomIn()`, `zoomOut()`, `fitToWidth()`, `setReadingMode(_:)`,
`reveal(page:rectFromTop:)` (scroll to a SyncTeX target), and `apply(page:data:)` to replace one
page with a newly typeset one.

Without a view, a page can be rendered and its text read directly:

```swift
if let document = VellumDocument(url: url), let page = document.pages.first {
    let shown = DisplayPage(source: page, sourceIndex: 0, geometry: page.geometry)
    let size = page.geometry.size
    let image = Renderer.render(shown, pixelWidth: Int(size.width * 2), pixelHeight: Int(size.height * 2),
                                dark: false, backing: .image)?.cgImage
    print(page.text.string)
}
```

## Tests and benchmarks

The tests compile small TeX documents in `Tests/VellumTests/Fixtures` with latexmk into a
temporary folder. They are skipped when TeX is not installed. They compare Vellum's rendering
with PDFKit's and check text, links, reading mode, Type 1 fonts and display lists.

`vellum-bench` (run it without arguments for the list of commands) measures render and text
extraction times, the first paint of a document, live page updates, and the memory of the
render cache.
