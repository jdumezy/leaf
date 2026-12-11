<p align="center"><img src="docs/images/leaf.png" width="128" alt="Leaf"></p>

<h1 align="center">Leaf</h1>

<p align="center">A native macOS LaTeX editor with instant live preview.</p>

<p align="center"><img src="docs/images/screenshot.png" alt="Leaf with a LaTeX source and its live PDF side by side"></p>

## Features

- Live preview as you type: only the page you edit is re-typeset, in tens of milliseconds.
- Source, PDF or split view; double-click the PDF to jump to the source.
- Errors on their lines, `chktex` hints, equation popup.
- `\cite` completion over your `.bib` files and cryptobib, with Crossref and IACR ePrint import.
- Vim mode, Markdown preview with math and Mermaid, one-click git commit.
- `leaf build <folder>` prints `file:line: error` for coding agents.

## How it works

- **Sprig** keeps LuaLaTeX running with a snapshot after every page, so an edit resumes from the page before it instead of compiling from the start. Document code runs sandboxed. See [docs/sprig.md](docs/sprig.md).
- **Vellum** is Leaf's own PDF viewer: it draws pages off-screen and swaps them in whole, with dark pages and a column-by-column reading mode. See [docs/vellum.md](docs/vellum.md).

## Requirements

- macOS 26 or later on Apple silicon
- TeX Live (MacTeX)
- To build: Xcode 26 and Rust

## Build

```sh
scripts/build.sh     # builds build.noindex/Leaf.app
scripts/install.sh   # copies it to /Applications
```

## License

GNU General Public License, version 2 only (GPL-2.0-only). See [LICENSE](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md).

---

AI Disclosure: Claude and ChatGPT were extensively used for this project.
