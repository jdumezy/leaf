// Bibliography search over a prebuilt inverted index.
//
// Every entry is split into normalized words, tagged with the field they come
// from. The vocabulary is sorted, so the words starting with a query term form
// one contiguous range, and so do their postings. A query is answered from
// postings: no entry text is scanned, except to award the phrase bonus to the
// few candidates that could still reach the top.

use std::cmp::{Ordering, Reverse};
use std::collections::{HashMap, HashSet};
use std::fmt::Write;
use std::hash::{BuildHasherDefault, Hasher};
use std::sync::{Arc, Mutex};

use super::normalize::{clean, words};
use super::parse::File;
use crate::json;

// Posting fields (low 3 bits of a posting).
const KEY: u32 = 0;
const TITLE: u32 = 1;
const AUTHORS: u32 = 2;
const VENUE: u32 = 3;
const YEAR: u32 = 4;
// Substrings of word initials ("lwe" in "On Lattices, Learning With Errors").
const INITIALS: u32 = 5;
// The label of a key ("gentry" in "STOC:Gentry09"): the authors' names.
const LABEL: u32 = 6;

const EXACT_KEY: u32 = 3_000_000;
const PREFIX_KEY: u32 = 2_000_000;
// Exact words outrank partial words of the same field. The spelling of a key
// and the author's name carry more evidence than venue words.
const EXACT: [u16; 5] = [95, 78, 125, 61, 110];
const PREFIX: [u16; 5] = [72, 53, 69, 42, 44];
const INITIALS_SCORE: u16 = 50;
const MAX_ACRONYM: usize = 4;
const LABEL_BONUS: u32 = 40;
const PHRASE_BONUS: [u32; 3] = [32, 32, 16];
const MAX_PHRASE_BONUS: u32 = 32 + 32 + 16;

// Per-entry accumulator of the current term: best field score, plus a flag
// for a match of the key label. MARK flags a candidate without a match yet.
const LABEL_FLAG: u16 = 0x8000;
const MARK: u16 = 1;

pub(super) struct Indexed {
    file: u32,
    entry: u32,
    year: u32,
    /// Display values: title, authors, venue, year.
    fields: [Option<Arc<str>>; 4],
    /// Normalized words of title, authors and venue, for the phrase bonus.
    text: Box<str>,
    ends: [u32; 3],
}

impl Indexed {
    fn field(&self, n: usize) -> &str {
        let start = if n > 0 {
            self.ends[n - 1] as usize + 1
        } else {
            0
        };
        &self.text[start..self.ends[n] as usize]
    }

    fn phrase_bonus(&self, phrase: &str) -> u32 {
        let mut bonus = 0;
        for (n, value) in PHRASE_BONUS.iter().enumerate() {
            let field = self.field(n);
            let bytes = field.as_bytes();
            if field.match_indices(phrase).any(|(i, _)| {
                (i == 0 || bytes[i - 1] == b' ')
                    && bytes.get(i + phrase.len()).is_none_or(|&b| b == b' ')
            }) {
                bonus += value;
            }
        }
        bonus
    }
}

/// Multiplicative hasher for the vocabulary build: std's SipHash is several
/// times slower on millions of short words, and the input is not adversarial
/// enough to matter (a worst case only slows indexing, in the background).
#[derive(Default)]
struct WordHasher(u64);

impl Hasher for WordHasher {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        const K: u64 = 0x517c_c1b7_2722_0a95;
        let mut hash = self.0;
        let (chunks, rest) = bytes.as_chunks::<8>();
        for chunk in chunks {
            hash = (hash.rotate_left(5) ^ u64::from_le_bytes(*chunk)).wrapping_mul(K);
        }
        for &b in rest {
            hash = (hash.rotate_left(5) ^ u64::from(b)).wrapping_mul(K);
        }
        self.0 = hash;
    }
}

pub(super) struct Builder {
    entries: Vec<Indexed>,
    keys: Vec<(Box<str>, u32)>,
    words: HashMap<Box<str>, u32, BuildHasherDefault<WordHasher>>,
    postings: Vec<(u32, u32)>,
    // Scratch buffers reused across entries.
    text: String,
    initials: String,
    label: String,
    tokens: Vec<(u32, u32, u32)>,
    ids: Vec<u64>,
}

impl Builder {
    pub fn with_capacity(count: usize) -> Self {
        Self {
            entries: Vec::with_capacity(count),
            keys: Vec::with_capacity(count),
            words: HashMap::default(),
            postings: Vec::with_capacity(count * 40),
            text: String::new(),
            initials: String::new(),
            label: String::new(),
            tokens: Vec::new(),
            ids: Vec::new(),
        }
    }

    /// `fields`: title, authors, venue, year (resolved and cleaned).
    pub fn push(&mut self, file: usize, entry: usize, key: &str, fields: [Option<Arc<str>>; 4]) {
        let id = self.entries.len() as u32;
        let key = clean(key).to_lowercase();
        let text = &mut self.text;
        text.clear();
        // Layout: title, authors, venue, year, key, initials, separated by spaces.
        let mut ends = [0usize; 5];
        for (n, value) in fields.iter().enumerate() {
            words(text, value.as_deref().unwrap_or(""));
            ends[n] = text.len();
            text.push(' ');
        }
        words(text, &key);
        ends[4] = text.len();

        let tokens = &mut self.tokens;
        tokens.clear();
        let mut start = 0;
        for (n, &end) in ends.iter().enumerate() {
            let field = [TITLE, AUTHORS, VENUE, YEAR, KEY][n];
            split_words(&text[start..end], start, field, tokens);
            start = end + 1;
        }
        // Split key words at letter/digit boundaries: "gentry09" -> "gentry", "09".
        let key_start = ends[3] + 1;
        let mut pos = key_start;
        for word in text[key_start..ends[4]].split(' ') {
            let bytes = word.as_bytes();
            let mut run = 0;
            for i in 1..=bytes.len() {
                if i == bytes.len() || bytes[i].is_ascii_digit() != bytes[i - 1].is_ascii_digit() {
                    if run > 0 || i < bytes.len() {
                        tokens.push(((pos + run) as u32, (pos + i) as u32, KEY));
                    }
                    run = i;
                }
            }
            pos += word.len() + 1;
        }
        // The label names the authors: the leading letters after the last ':'
        // of the key ("gentry" in "STOC:Gentry09", "ckks" in "AC:CKKS17").
        self.label.clear();
        words(&mut self.label, key.rsplit(':').next().unwrap_or(""));
        let label = self.label.split(' ').next().unwrap_or("");
        let first = &label[..label
            .bytes()
            .position(|b| b.is_ascii_digit())
            .unwrap_or(label.len())];
        if !first.is_empty()
            && let Some(at) = text[key_start..ends[4]].rfind(first)
        {
            let at = key_start + at;
            tokens.push((at as u32, (at + first.len()) as u32, LABEL));
        }

        // Initials, indexed by every suffix so that a term matches any substring.
        let initials = &mut self.initials;
        initials.clear();
        title_initials(&text[..ends[0]], initials);
        author_initials(
            fields[1].as_deref().unwrap_or(""),
            &text[ends[0] + 1..ends[1]],
            initials,
        );
        title_initials(&text[ends[1] + 1..ends[2]], initials);
        text.push(' ');
        let mut pos = text.len();
        text.push_str(initials);
        for word in initials.split(' ') {
            // Suffixes are capped: acronyms longer than that are not searched.
            for (i, _) in word.char_indices() {
                let suffix = &word[i..];
                let end = suffix
                    .char_indices()
                    .nth(MAX_ACRONYM)
                    .map_or(suffix.len(), |(n, _)| n);
                if end >= 2 {
                    tokens.push(((pos + i) as u32, (pos + i + end) as u32, INITIALS));
                }
            }
            pos += word.len() + 1;
        }

        let ids = &mut self.ids;
        ids.clear();
        for &(start, end, field) in tokens.iter() {
            let word = &text[start as usize..end as usize];
            let word_id = match self.words.get(word) {
                Some(&word_id) => word_id,
                None => {
                    let word_id = self.words.len() as u32;
                    self.words.insert(word.into(), word_id);
                    word_id
                }
            };
            ids.push(u64::from(word_id) << 3 | u64::from(field));
        }
        ids.sort_unstable();
        ids.dedup();
        self.postings.extend(
            ids.iter()
                .map(|&t| ((t >> 3) as u32, id << 3 | (t & 7) as u32)),
        );

        let year = fields[3]
            .as_deref()
            .and_then(|v| v.trim().parse().ok())
            .unwrap_or(0);
        self.keys.push((key.into_boxed_str(), id));
        self.entries.push(Indexed {
            file: file as u32,
            entry: entry as u32,
            year,
            fields,
            text: text[..ends[2]].into(),
            ends: [ends[0] as u32, ends[1] as u32, ends[2] as u32],
        });
    }

    pub fn finish(self, files: Vec<Arc<File>>) -> Catalog {
        let Self {
            entries,
            mut keys,
            words,
            postings,
            ..
        } = self;
        keys.sort_unstable();
        let mut vocab: Vec<(Box<str>, u32)> = words.into_iter().collect();
        vocab.sort_unstable();
        let mut rank = vec![0u32; vocab.len()];
        for (r, (_, id)) in vocab.iter().enumerate() {
            rank[*id as usize] = r as u32;
        }
        // Counting sort of the postings by word; entries stay in order.
        let mut starts = vec![0u32; vocab.len() + 1];
        for &(id, _) in &postings {
            starts[rank[id as usize] as usize + 1] += 1;
        }
        for i in 1..starts.len() {
            starts[i] += starts[i - 1];
        }
        let mut fill = starts.clone();
        let mut sorted = vec![0u32; postings.len()];
        for &(id, posting) in &postings {
            let slot = &mut fill[rank[id as usize] as usize];
            sorted[*slot as usize] = posting;
            *slot += 1;
        }
        drop(postings);
        let mut arena = String::with_capacity(vocab.iter().map(|(w, _)| w.len()).sum());
        let mut word_ends = Vec::with_capacity(vocab.len());
        for (word, _) in &vocab {
            arena.push_str(word);
            word_ends.push(arena.len() as u32);
        }
        Catalog {
            files,
            entries,
            keys,
            arena,
            word_ends,
            starts,
            postings: sorted,
            scratch: Mutex::new(Vec::new()),
        }
    }
}

fn split_words(text: &str, offset: usize, field: u32, tokens: &mut Vec<(u32, u32, u32)>) {
    let mut pos = offset;
    for word in text.split(' ') {
        if !word.is_empty() {
            tokens.push((pos as u32, (pos + word.len()) as u32, field));
        }
        pos += word.len() + 1;
    }
}

fn title_initials(text: &str, output: &mut String) {
    let start = output.len();
    let words = || text.split(' ').filter(|word| !word.is_empty());
    let initial = |word: &str| word.chars().next();
    output.extend(words().filter_map(initial));
    if output.len() == start {
        return;
    }
    let full_len = output.len() - start;
    output.push(' ');
    let short_start = output.len();
    output.extend(
        words()
            .filter(|word| {
                !matches!(
                    *word,
                    "and"
                        | "or"
                        | "of"
                        | "the"
                        | "a"
                        | "an"
                        | "in"
                        | "on"
                        | "to"
                        | "for"
                        | "from"
                        | "with"
                        | "using"
                )
            })
            .filter_map(initial),
    );
    match output.len() - short_start {
        n if n == 0 || n == full_len => output.truncate(short_start),
        _ => output.push(' '),
    }
}

fn author_initials(raw: &str, normalized: &str, output: &mut String) {
    for author in normalized.split(" and ") {
        let start = output.len();
        output.extend(author.split(' ').filter_map(|word| word.chars().next()));
        if output.len() > start {
            output.push(' ');
        }
    }

    // Both "First Last" and "Last, First" are standard BibTeX name forms.
    let start = output.len();
    let mut surnames = 0;
    for author in raw.split(" and ") {
        let surname = author
            .split(',')
            .next()
            .and_then(|part| part.split_whitespace().next_back());
        if let Some(initial) = surname.and_then(|name| name.chars().find(|c| c.is_alphanumeric())) {
            output.extend(initial.to_lowercase());
            surnames += 1;
        }
    }
    if surnames > 1 {
        output.push(' ');
    } else {
        output.truncate(start);
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
struct Hit {
    score: u32,
    year: u32,
    index: u32,
}

/// Best first: higher score, then more recent, then earlier in the files.
fn best_first(a: &Hit, b: &Hit) -> Ordering {
    (Reverse(a.score), Reverse(a.year), a.index).cmp(&(Reverse(b.score), Reverse(b.year), b.index))
}

/// Keep the `limit` best hits, sorted best first.
fn top(hits: &mut Vec<Hit>, limit: usize) {
    if hits.len() > limit {
        hits.select_nth_unstable_by(limit, best_first);
        hits.truncate(limit);
    }
    hits.sort_unstable_by(best_first);
}

pub(super) struct Catalog {
    files: Vec<Arc<File>>,
    entries: Vec<Indexed>,
    /// Lowercased keys, sorted, with their entry.
    keys: Vec<(Box<str>, u32)>,
    /// Sorted vocabulary: word i is arena[word_ends[i - 1]..word_ends[i]].
    arena: String,
    word_ends: Vec<u32>,
    /// Postings of word i: postings[starts[i]..starts[i + 1]], each `entry << 3 | field`.
    starts: Vec<u32>,
    postings: Vec<u32>,
    /// Per-entry accumulator, reused across searches.
    scratch: Mutex<Vec<u16>>,
}

impl Catalog {
    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    fn word(&self, i: usize) -> &str {
        let start = if i > 0 {
            self.word_ends[i - 1] as usize
        } else {
            0
        };
        &self.arena[start..self.word_ends[i] as usize]
    }

    /// The words starting with `term`, as a range of the vocabulary.
    fn prefix_range(&self, term: &str) -> (usize, usize) {
        let n = self.word_ends.len();
        let lo = partition(n, |i| self.word(i) < term);
        let hi = lo + partition(n - lo, |i| self.word(lo + i).starts_with(term));
        (lo, hi)
    }

    fn posting_count(&self, (lo, hi): (usize, usize)) -> usize {
        (self.starts[hi] - self.starts[lo]) as usize
    }

    /// Fold the score of `term` into `best` for every entry it matches. With
    /// `only_marked`, entries whose slot is zero are skipped; otherwise
    /// `first` is called for each entry the first time it is touched.
    fn score_term(
        &self,
        term: &str,
        (lo, hi): (usize, usize),
        best: &mut [u16],
        only_marked: bool,
        mut first: impl FnMut(u32),
    ) {
        let initials = term.len() >= 2;
        for w in lo..hi {
            let exact = w == lo && self.word(w) == term;
            let range = self.starts[w] as usize..self.starts[w + 1] as usize;
            for &posting in &self.postings[range] {
                let entry = (posting >> 3) as usize;
                let field = posting & 7;
                let value = match field {
                    // Only a whole name: "fhe" must not favor "FHESBD12".
                    LABEL if exact => LABEL_FLAG,
                    LABEL => continue,
                    INITIALS if initials => INITIALS_SCORE,
                    INITIALS => continue,
                    _ if exact => EXACT[field as usize],
                    _ => PREFIX[field as usize],
                };
                let slot = &mut best[entry];
                if *slot == 0 {
                    if only_marked {
                        continue;
                    }
                    first(entry as u32);
                }
                *slot =
                    (*slot | value) & LABEL_FLAG | (*slot & !LABEL_FLAG).max(value & !LABEL_FLAG);
            }
        }
    }

    pub fn search(&self, query: &str, limit: usize) -> String {
        let raw = clean(query).to_lowercase();
        let mut phrase = String::with_capacity(raw.len());
        words(&mut phrase, &raw);
        let mut terms: Vec<&str> = phrase.split(' ').filter(|w| !w.is_empty()).collect();
        terms.sort_unstable();
        terms.dedup();

        if raw.is_empty() {
            let mut hits: Vec<Hit> = (0..self.entries.len() as u32)
                .map(|index| Hit {
                    score: 0,
                    year: self.entries[index as usize].year,
                    index,
                })
                .collect();
            top(&mut hits, limit);
            return self.json(&hits);
        }
        // Keys starting with the whole query outrank every word match, so
        // words are only searched when there are fewer than `limit` of them.
        let lo = self
            .keys
            .partition_point(|(key, _)| key.as_ref() < raw.as_str());
        let mut hits: Vec<Hit> = self.keys[lo..]
            .iter()
            .take_while(|(key, _)| key.starts_with(raw.as_str()))
            .map(|(key, index)| Hit {
                score: if key.len() == raw.len() {
                    EXACT_KEY
                } else {
                    PREFIX_KEY + 1024u32.saturating_sub((key.len() - raw.len()) as u32)
                },
                year: self.entries[*index as usize].year,
                index: *index,
            })
            .collect();
        if hits.len() < limit {
            let by_key: HashSet<u32> = hits.iter().map(|hit| hit.index).collect();
            let words = self.term_hits(&terms, &phrase, limit);
            hits.extend(words.into_iter().filter(|hit| !by_key.contains(&hit.index)));
        }
        top(&mut hits, limit);
        self.json(&hits)
    }

    fn term_hits(&self, terms: &[&str], phrase: &str, limit: usize) -> Vec<Hit> {
        if terms.is_empty() {
            return Vec::new();
        }
        let mut ranges: Vec<_> = terms
            .iter()
            .map(|&term| (term, self.prefix_range(term)))
            .collect();
        if ranges.iter().any(|(_, (lo, hi))| lo == hi) {
            return Vec::new();
        }
        // Most selective term first: later terms only filter its candidates.
        ranges.sort_by_key(|&(_, range)| self.posting_count(range));

        let mut guard = self.scratch.try_lock();
        let mut local = Vec::new();
        let best: &mut Vec<u16> = match guard.as_deref_mut() {
            Ok(scratch) => scratch,
            Err(_) => &mut local,
        };
        // Invariant between searches: every slot is zero.
        best.resize(self.entries.len(), 0);

        let mut candidates: Vec<(u32, u32)> = Vec::new();
        let mut touched = Vec::new();
        let (term, range) = ranges[0];
        self.score_term(term, range, best, false, |e| touched.push(e));
        for e in touched {
            let value = std::mem::take(&mut best[e as usize]);
            if let Some(score) = term_score(value) {
                candidates.push((e, score));
            }
        }
        for &(term, range) in &ranges[1..] {
            if candidates.is_empty() {
                break;
            }
            for &(e, _) in &candidates {
                best[e as usize] = MARK;
            }
            self.score_term(term, range, best, true, |_| {});
            candidates.retain_mut(|(e, score)| {
                let value = std::mem::take(&mut best[*e as usize]);
                term_score(value).is_some_and(|s| {
                    *score += s;
                    true
                })
            });
        }
        drop(guard);

        let mut hits: Vec<Hit> = candidates
            .into_iter()
            .map(|(index, score)| Hit {
                score,
                year: self.entries[index as usize].year,
                index,
            })
            .collect();
        if terms.len() > 1 {
            // Only hits that can still reach the top `limit` need the bonus.
            let threshold = if limit > 0 && hits.len() > limit {
                hits.select_nth_unstable_by(limit - 1, best_first);
                hits[limit - 1].score
            } else {
                0
            };
            for hit in &mut hits {
                if hit.score + MAX_PHRASE_BONUS >= threshold {
                    hit.score += self.entries[hit.index as usize].phrase_bonus(phrase);
                }
            }
        }
        for hit in &mut hits {
            hit.score = hit.score.min(PREFIX_KEY - 1);
        }
        hits
    }

    fn json(&self, hits: &[Hit]) -> String {
        let mut out = String::with_capacity(64 + hits.len() * 320);
        out.push('[');
        for hit in hits {
            let indexed = &self.entries[hit.index as usize];
            let file = &self.files[indexed.file as usize];
            let entry = &file.entries[indexed.entry as usize];
            if out.len() > 1 {
                out.push(',');
            }
            out.push_str("{\"key\":");
            json::string(&mut out, entry.key.get(&file.source));
            for (label, value) in ["title", "authors", "venue", "year"]
                .into_iter()
                .zip(&indexed.fields)
            {
                let _ = write!(out, ",\"{label}\":");
                json::string(&mut out, value.as_deref().unwrap_or(""));
            }
            out.push_str(",\"type\":");
            json::string(&mut out, &entry.kind.get(&file.source).to_ascii_lowercase());
            out.push_str(",\"file\":");
            json::string(&mut out, &file.path);
            let _ = write!(out, ",\"line\":{},\"score\":{}}}", entry.line, hit.score);
        }
        out.push(']');
        out
    }
}

/// First index of 0..n for which the monotone predicate `before` is false.
fn partition(n: usize, before: impl Fn(usize) -> bool) -> usize {
    let (mut lo, mut hi) = (0, n);
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if before(mid) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    lo
}

fn term_score(value: u16) -> Option<u32> {
    let score = u32::from(value & !LABEL_FLAG);
    let bonus = if value & LABEL_FLAG != 0 {
        LABEL_BONUS
    } else {
        0
    };
    (score > u32::from(MARK)).then_some(score + bonus)
}
