// C ABI of the Rust core (core/). All offsets and lengths are in UTF-16 code units,
// matching NSString indexing on the Swift side. Strings returned as char* are UTF-8,
// NUL-terminated, owned by Rust, and must be released with leaf_free_string.
#ifndef LEAF_CORE_H
#define LEAF_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// Tokenizer (syntax highlighting)

enum {
    LEAF_TOK_TEXT = 0,          // never emitted; gaps between tokens are plain text
    LEAF_TOK_COMMAND = 1,       // \foo, \\, \{, control symbols
    LEAF_TOK_COMMENT = 2,       // % ... end of line
    LEAF_TOK_TODO = 3,          // comment starting with a tag word: TODO, FIX, FIXME, COMMENT or AI (case-sensitive, optional colon)
    LEAF_TOK_MATH = 4,          // content of a math region (inline or display), excluding delimiters
    LEAF_TOK_MATH_DELIM = 5,    // $, $$, \( \) \[ \] and \begin{equation} / \end{equation} etc. of math environments
    LEAF_TOK_ENV_NAME = 6,      // the name inside \begin{...} / \end{...}
    LEAF_TOK_BRACE = 7,         // { } [ ]
    LEAF_TOK_SECTION = 8,       // \part \chapter \section \subsection \subsubsection \paragraph (and starred) command names
    LEAF_TOK_VERBATIM = 9,      // contents of verbatim-like environments (verbatim, lstlisting, minted, comment) and \verb|..|
};

typedef struct {
    uint32_t start;
    uint32_t len;
    uint8_t kind;
} LeafToken;

// Tokenize the whole text. Writes at most `cap` tokens to `out`, in order, non-overlapping.
// Returns the total number of tokens; if it is > cap, call again with a bigger buffer.
size_t leaf_tokenize(const uint16_t *text, size_t len, LeafToken *out, size_t cap);

// Incremental tokenizing. A checkpoint is a position where the scanner holds no state (no open
// math or verbatim): scanning from it gives exactly the tokens a scan from the start gives after it.
typedef struct {
    size_t tokens;       // total tokens (may exceed cap: call again with a bigger buffer)
    size_t checkpoints;  // total checkpoints (may exceed checkpoint_cap)
    size_t end;          // where the scan stopped: a stop position, or len
} LeafTokenizeResult;

// Tokenize from `start` (0, or a checkpoint of an earlier scan whose text before it is unchanged).
// Reports checkpoints at least `spacing` apart, and stops at the first checkpoint >= min_end found in
// `stops` (sorted; checkpoints of the earlier scan after the edit, shifted to the new text): from
// there the earlier tokens, shifted, still hold. Pass no stops to scan to the end.
void leaf_tokenize_from(const uint16_t *text, size_t len, size_t start, size_t min_end,
                        const uint32_t *stops, size_t stop_count, size_t spacing,
                        LeafToken *out, size_t cap, uint32_t *checkpoints, size_t checkpoint_cap,
                        LeafTokenizeResult *result);

// Like leaf_math_region_at, scanning from `start`: 0 or a checkpoint strictly before `offset`.
int leaf_math_region_from(const uint16_t *text, size_t len, size_t start, size_t offset,
                          uint32_t *content_start, uint32_t *content_len, int *is_display);

// Math region containing UTF-16 offset `offset` (a caret position: offset == end of region counts as inside).
// On success returns 1 and sets the content range (excluding delimiters) and whether it is display math.
// Returns 0 if the offset is not inside math.
int leaf_math_region_at(const uint16_t *text, size_t len, size_t offset,
                        uint32_t *content_start, uint32_t *content_len, int *is_display);

// ---------------------------------------------------------------------------
// Outline (document structure)

// JSON array: [{"level":0..6,"kind":"section","title":"...","offset":N,"line":N}]
// level: part=0, chapter=1, section=2, subsection=3, subsubsection=4, paragraph=5, frame=6 (beamer \begin{frame}{Title} or \frametitle).
// line is 0-based. Ignores commented-out lines.
char *leaf_outline_json(const uint16_t *text, size_t len);

// ---------------------------------------------------------------------------
// Macros defined in a preamble, for the equation preview.
// JSON object: {"\\R":"\\mathbb{R}", "\\norm":"\\left\\lVert #1 \\right\\rVert", ...}
// Handles \newcommand, \renewcommand, \providecommand, \DeclareMathOperator(*), \def (simple), with argument counts
// (KaTeX macro syntax uses #1..#9 in the expansion; optional default first arg may be dropped).
char *leaf_macros_json(const uint16_t *text, size_t len);

// ---------------------------------------------------------------------------
// Bibliography index

typedef struct LeafBibIndex LeafBibIndex;

LeafBibIndex *leaf_bib_new(void);
void leaf_bib_free(LeafBibIndex *index);

// Add or replace all entries coming from `path` (UTF-8 path, UTF-8 file contents).
// @string definitions are shared across all files of the index (cryptobib keeps them in abbrev*.bib).
void leaf_bib_set_file(LeafBibIndex *index, const char *path, const uint8_t *contents, size_t len);
void leaf_bib_load_file(LeafBibIndex *index, const char *path);
void leaf_bib_remove_file(LeafBibIndex *index, const char *path);
size_t leaf_bib_count(const LeafBibIndex *index);

// Fuzzy search by key, title, authors, venue, year. Returns a JSON array, best first:
// [{"key":"...","title":"...","authors":"...","year":"...","venue":"...","type":"inproceedings","file":"...","line":N,"score":N}]
// Fields are resolved (@string macros expanded, crossref inherited, braces and simple accents removed).
char *leaf_bib_search_json(const LeafBibIndex *index, const char *query, uint32_t limit);

// The raw BibTeX source of one entry, or NULL if unknown.
char *leaf_bib_entry_source(const LeafBibIndex *index, const char *key);

void leaf_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif
