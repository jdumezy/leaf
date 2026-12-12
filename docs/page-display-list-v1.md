# Sprig → Vellum: page display lists, v1

Implemented by the Sprig emitter (`engine/lua/sprig/displaylist.lua`) and Vellum's parser and renderer
(`Sources/Vellum/DisplayListCoding.swift`, `DisplayListRenderer.swift`). Extends the
[base format v0.1](page-display-list-v0.md): everything there still holds unless changed below.
A v0.1 file ("LDL0", version 0) is a valid v1 page; Vellum reads both.

## What v1 adds
- **Vector commands** (op 7): the drawing PGF/TikZ, tcolorbox and other `pdf_literal` users do,
  as a small, validated subset of PDF content operators. Such pages stop falling back to a PDF.
- **Glyph runs under a matrix** (op 6): text inside rotated or scaled boxes (TikZ nodes,
  `\rotatebox`), and glyphs drawn with font expansion (microtype under LuaLaTeX).
- **Vector state** flag: pages whose vector commands carry state from op to op.
- Colour stack 0 at page start (applies to v0.1 too, no format change): a page starts with the
  colour the pages before it left pushed on LaTeX's colour stack, as LuaTeX's backend writes it.

## Page file
```
magic   "LDL1"            4 bytes       ("LDL0" for a v0.1 page: version 0, no op 6/7)
version u16 = 1
flags   u16               bit0: the page also needs its PDF (fallback; never shown from the list)
                          bit1: vector state; draw every op, in order (no partial redraw)
                          bit2: Compare destinations follow the string pool
width   f32, height f32
nlines  u32, LINE × nlines            unchanged
nops    u32, OP × nops                tags 1–5 unchanged, plus 6 and 7
strings u32 byte length, pool         unchanged
anchors if bit2 is set, u32 count followed by count records
        u16 byte length, UTF-8 destination name, f32 x, f32 y
```
Compare destinations are optional in both LDL0 and LDL1.
Their coordinates are in page space and they do not affect line hashes or rendered pixels.
A writer uses "LDL1" only when the page has op 6 or 7.
A reader rejects ops 6 and 7 in an "LDL0" file, unknown tags, and unknown vector command codes.

### OP 6 `GLYPHS_MATRIX`
`font:u16, colour:u32, count:u16, text:u32, a b c d e f : 6 × f32`, then `count × (glyph:u16,
x:f32, y:f32)`. Like op 1, but the run is drawn under the matrix `[a b c d e f]` (PDF
convention, row vectors: a point p of the run lands on the page at p·M): the positions are in
the run's own space. Text boxes for selection and search are the glyph boxes mapped through M.
Writers fold translations into positions and use op 6 only for linear parts (rotation, scaling,
expansion: `[s 0 0 1 0 0]` with x positions divided by s).

### OP 7 `VECTOR`
`length:u32`, then `length` bytes of commands. Each command is a u8 code and its operands
(all numbers f32):

| code | command | operands | PDF |
|---|---|---|---|
| 1 | save | – | `q` |
| 2 | restore | – | `Q` |
| 3 | transform | a b c d e f | sets the user-space → page matrix for the following path |
| 4 | move | x y | `m` |
| 5 | line | x y | `l` |
| 6 | curve | x1 y1 x2 y2 x3 y3 | `c` |
| 7 | curve, first control = current point | x2 y2 x3 y3 | `v` |
| 8 | curve, second control = end point | x1 y1 x3 y3 | `y` |
| 9 | close | – | `h` |
| 10 | rect | x y w h | `re` |
| 20–28 | paint | – | `S s f f* B B* b b* n` (`F` is sent as `f`) |
| 29, 30 | clip | – | `W`, `W*` (applies after the next paint, as in PDF) |
| 40 | line width | w | `w` |
| 41, 42 | cap, join | u8 | `J`, `j` (0–2) |
| 43 | miter limit | m | `M` |
| 44 | dash | n:u16, n × f32, phase | `d` |
| 50, 51 | fill / stroke colour | r g b (0–1) | `rg`/`g`, `RG`/`G` |
| 52, 53 | fill / stroke alpha | α | `/pgf@ca<α> gs`, `/pgf@CA<α> gs` |

Semantics:
- `transform` is not part of the saved state: it is "the matrix of the next path". Writers send
  it before the first path command after any change (a path never spans a change).
- `save`/`restore` save and restore the graphics state, clip included; fill and stroke colour,
  alphas and line style are part of it. Initial state: black, opaque, width 1, butt caps,
  miter joins, miter limit 10, no dash.
- Glyph runs (ops 1, 6) and rules (op 2) carry their own colour (the fill colour and fill
  alpha at that point); they are drawn under the clip in force, between the vector commands
  that precede and follow them in op order.
- With flag bit1 the reader draws all ops in order, whatever damage it computed; the page's
  fingerprint covers the vector commands and run matrices.

### What Sprig sends as vectors, and what falls back
The emitter simulates LuaTeX's PDF backend: origin-mode literals move the origin to the current
TeX position, text and rules are placed relative to it under the current matrix, `\pdfsave`,
`\pdfrestore`, `\pdfsetmatrix` are origin literals `q`, `Q`, `a b c d 0 0 cm`; colour-stack
entries are page-mode literals. It needs the literal's text as a string: PGF's
`\pgfsys@invoke` and `\pgfsys@color@unstacked` are replaced (only when their definitions are
exactly pgfsys-luatex.def's) by Lua functions that build the same literal nodes from strings;
the PDF does not change. Other literals keep their token-list data and the page falls back.

Falls back (page sent as PDF, flag bit0): operators outside the table (`sh`, `Do` — e.g. PGF
transparency groups, fadings, patterns —, `BT`/`ET` text, `k`/`K` CMYK, `cs`/`sc`/`scn`, inline
images, `d0`/`d1`, marked content), strings, dictionaries, unknown `gs` resources, `cm`/`q`/`Q`
inside a path, origin moves inside a path, an unbalanced `Q`, images under transparency,
specials, late_lua, `pdf_literal` modes other than origin/page, links whose matrix changes
between start and end.

Links: LuaTeX places annotations at TeX's positions through the `\pdfsetmatrix` stack only (not
through literal `cm`); the emitter does the same, so link rectangles match the PDF's.

## Validation
`engine/bench/gate.sh OUT MAIN PAGES [ENGINE] [AUX]` writes a display list and a PDF of every
page (`sprig pagecheck --display-lists`), then `vellum-bench gate` renders each page both ways at
2.6× and compares pixels (mean |d| ≤ 0.5, ≤ 0.25 % of pixels off by more than 40) and link
rectangles (0.6 pt). The reference is the run's complete PDF (single pages cut mid-run lack
resources PGF writes at the end of the document, such as its opacity states).

## Changelog
- v1 (2026-12-11): ops 6 and 7, flag bit1, colour stack 0 at page start.
