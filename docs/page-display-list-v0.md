# Sprig → Vellum: page display lists, v0.1

Base format (v0.1). **Sprig** writes it at shipout (Lua); **Vellum** parses and draws it. Version 1, which
extends it, is described in [page-display-list-v1.md](page-display-list-v1.md).

## Why
Today a live edit costs about 85 ms (llncs): ~35 ms typesetting, then 45–60 ms writing a one-page PDF
(mostly embedding/subsetting fonts), then Leaf parses that PDF again and renders the whole page.
Sprig already has the typeset page as a node list at shipout. If it sends that page as a compact
display list instead of a PDF:
- no PDF writing, no font embedding, no PDF parsing on the live path;
- fonts are loaded once per session by Vellum and reused;
- Sprig can mark which lines changed, so Vellum redraws only those bands (a paragraph, not a page);
- every glyph run carries its source file/line and its Unicode text, so double-click-to-source and
  text selection work on the *live* page (today SyncTeX only knows the last full build), and Vellum
  needs no PDF text extraction for live pages.
Target: edit → pixels on screen bounded by typesetting time (~35–45 ms on llncs), with a few ms of render.

The real PDF from the user's chosen engine stays the final output and the fallback.

## Transport
Same JSON-lines protocol and per-page files as now. A page update is either
`{"page": n, "pdf": path, "gen": g}` (today, still valid) or
`{"page": n, "dl": path, "gen": g, "fonts": fonts_path_or_null}`.
`fonts` is set when the font table grew; it is the full table file (small), re-read by Vellum.
Leaf → Sprig adds `{"visible": [first, last]}` (1-based pages on screen) so Sprig typesets those first
and may defer the others (merges with Sprig's "visible page first" work).

## Page file (binary, little-endian)
```
magic   "LDL0"            4 bytes
version u16 = 0
flags   u16               bit0 reserved (fallback pages are sent as ordinary {"page","pdf"} events instead)
width   f32, height f32   page size in bp (PDF points), origin bottom-left like PDF
nlines  u32               then nlines LINE records
nops    u32               then nops OP records
strings u32 byte length   then a UTF-8 string pool (ops refer to offsets)
```
LINE (one per shipped hlist line / rule block / float box, in reading order):
`x0 y0 x1 y1 : f32` bounding box, `hash : u64` of its content (glyphs, positions relative to the box,
fonts, colours), `file : u16` (index in the font/file table's file list), `line : u32` (source line of
its first glyph), `firstOp : u32`, `opCount : u32`.
Vellum redraws only lines whose (hash, position) changed versus the page it is showing (damage =
union of old and new boxes of changed lines; unchanged lines keep their pixels).

OP kinds (u8 tag, then fields):
- `1 GLYPHS`  font:u16, colour:u32 RGBA, count:u16, text:u32 (string-pool offset of the UTF-8 the
  glyphs represent, NUL-terminated), then count × (glyph:u16, x:f32, y:f32) absolute page positions
  of each glyph origin. `glyph` is the glyph index in the font file (OpenType/TrueType GID; for
  Type 1 the code in the font's encoding, see fonts).
- `2 RULE`    x y w h : f32, colour:u32
- `3 IMAGE`   path:u32 (string pool), page:u16 (for PDF images), transform: 6 × f32
- `4 LINK`    x0 y0 x1 y1 : f32, kind:u8 (0 = internal: page:u16 + y:f32; 1 = URL: string offset)
- `5 PDFOPS`  raw PDF content-stream operators (pdf_literal / TikZ / pgf), string offset + length,
  current transform 6 × f32. v0: Sprig may instead set the page's fallback flag; Vellum may
  implement a subset (paths, fill, stroke, colour, clip, transforms) later.

## Font table file (binary)
`"LDF0"`, u16 version, u16 nfonts, then per font: `id:u16, format:u8 (0 OTF/CFF, 1 TrueType,
2 Type 1 .pfb), faceIndex:u16, size:f32 (bp), path:string`, and for Type 1 an encoding vector
(256 glyph names) so codes map to charstrings. Then `nfiles:u16` and each source file path (for LINE.file).
Sprig resolves virtual fonts itself (expands `characters[c].commands`) so ops only reference real fonts.

## Rendering notes for Vellum
- OTF/TTF via CGFont from the file path (cache per path+face); glyphs drawn with
  CGContextShowGlyphsAtPositions / CTFontDrawGlyphs at the given positions.
- Type 1 (.pfb): LuaLaTeX without unicode-math sets math (cmmi, cmsy, cmex, msam…) in Type 1, so this
  is the common case for papers. CoreText cannot load Type 1: write a small Type 1 reader
  (eexec decryption, charstring interpreter → CGPath, cached per glyph).
- Dark mode, already-dark pages, the edge: same look as the PDF path.
- Pixel diff tests: render the display list and the matching PDF page, compare (tolerate AA).

## Clarifications (v0.1, no byte-layout change)
- Fallback: a page Sprig cannot express is sent as a normal `{"page": n, "pdf": path, "gen": g}` event. No display list is written for it.
- Colours: u32 value 0xRRGGBBAA (R in the high byte), stored little-endian.
- Strings in the font table: u16 byte length, then UTF-8.
- IMAGE transform: raster images map the unit square; PDF images map their own page space (media box).
- LINK internal page numbers are 1-based. Source lines (LINE.line) are 1-based.
- Ops outside any text line (links, floats' rules…) go in a LINE record of their own with its own box and hash.
- Line hashes must not depend on font ids: hash fonts by (path, face index, size), so reassigned ids don't mark every line changed.
- Known v0 limit, for v1: no per-glyph text length, so a ligature's characters can't be selected separately.

## Changelog
- v0.1 (2026-12-11): clarifications from the first implementation.
- v0 (2026-12-11): first draft.
