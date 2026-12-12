use std::borrow::Cow;
use std::ops::{Deref, Range};
use std::sync::{Arc, Mutex, Weak};

pub(super) const TITLE: usize = 0;
pub(super) const AUTHOR: usize = 1;
pub(super) const YEAR: usize = 2;
pub(super) const BOOKTITLE: usize = 3;
pub(super) const JOURNAL: usize = 4;
pub(super) const HOWPUBLISHED: usize = 5;
pub(super) const CROSSREF: usize = 6;
pub(super) const FIELD_COUNT: usize = CROSSREF + 1;

#[derive(Clone, Copy)]
pub(super) enum Form {
    Literal,
    Macro,
    Expression,
}

/// A byte range of a file. Offsets are u32 (files are capped at 4 GiB) to
/// keep the per-entry footprint small: cryptobib has ~10^5 entries per file.
#[derive(Clone, Copy)]
pub(super) struct Span {
    start: u32,
    end: u32,
}

impl Span {
    fn new(range: Range<usize>) -> Self {
        Self {
            start: range.start as u32,
            end: range.end as u32,
        }
    }

    pub fn get(self, source: &str) -> &str {
        &source[self.start as usize..self.end as usize]
    }
}

#[derive(Clone, Copy)]
pub(super) struct Value {
    span: Span,
    pub form: Form,
}

impl Value {
    pub fn raw(self, source: &str) -> &str {
        self.span.get(source)
    }
}

pub(super) struct Entry {
    pub key: Span,
    pub kind: Span,
    pub raw: Span,
    pub line: u32,
    pub fields: [Option<Value>; FIELD_COUNT],
}

pub(super) struct File {
    pub path: String,
    pub parsed: Arc<ParsedFile>,
}

impl Deref for File {
    type Target = ParsedFile;

    fn deref(&self) -> &ParsedFile {
        &self.parsed
    }
}

/// All spans are relative to the source. Only File carries a project-specific path.
pub(super) struct ParsedFile {
    pub source: String,
    pub definitions: Vec<(Span, Value)>,
    pub entries: Vec<Entry>,
}

impl ParsedFile {
    pub fn shared(contents: Cow<'_, [u8]>) -> Arc<Self> {
        // Small local bibliographies are cheap and usually unique to the project.
        if contents.len() < 1024 * 1024 {
            return Arc::new(Self::parse(contents));
        }
        static FILES: Mutex<Vec<Weak<ParsedFile>>> = Mutex::new(Vec::new());
        let lookup = |files: &[Weak<Self>], bytes: &[u8]| {
            files
                .iter()
                .filter_map(Weak::upgrade)
                .find(|f| f.source.as_bytes() == bytes)
        };
        {
            let mut files = FILES.lock().unwrap_or_else(|e| e.into_inner());
            files.retain(|f| f.strong_count() != 0);
            if let Some(found) = lookup(&files, &contents) {
                return found;
            }
        }
        // Parsing is independent across projects. Recheck if both parsed a copy concurrently.
        let parsed = Arc::new(Self::parse(contents));
        let mut files = FILES.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(found) = lookup(&files, parsed.source.as_bytes()) {
            return found;
        }
        files.push(Arc::downgrade(&parsed));
        parsed
    }

    fn parse(contents: Cow<'_, [u8]>) -> Self {
        let mut source = match contents {
            Cow::Borrowed(bytes) => {
                String::from_utf8_lossy(&bytes[..bytes.len().min(u32::MAX as usize)]).into_owned()
            }
            Cow::Owned(mut bytes) => {
                bytes.truncate(u32::MAX as usize);
                String::from_utf8(bytes)
                    .unwrap_or_else(|err| String::from_utf8_lossy(err.as_bytes()).into_owned())
            }
        };
        if source.len() > u32::MAX as usize {
            // Replacement characters grew the text: drop the tail.
            let mut end = u32::MAX as usize;
            while !source.is_char_boundary(end) {
                end -= 1;
            }
            source.truncate(end);
        }
        let mut definitions = Vec::new();
        let mut entries = Vec::new();
        let mut parser = Parser::new(source.as_bytes(), 0);
        let mut line_pos = 0;
        let mut line = 0;
        while let Some(start) = parser.next_entry() {
            match parser.entry(start) {
                Some(Parsed::Entry(mut entry)) => {
                    line += lines(source.as_bytes(), line_pos..start);
                    line_pos = start;
                    entry.line = line as u32;
                    entries.push(entry);
                }
                Some(Parsed::Definition(name, value)) => definitions.push((Span::new(name), value)),
                Some(Parsed::Ignored) => {}
                None => {
                    // A broken value may have consumed the rest of the file. Retry
                    // from the first plausible entry header encountered in it.
                    if let Some(recovery) = parser.recovery.take() {
                        parser.recovering_until = parser.recovering_until.max(parser.pos);
                        parser.pos = recovery;
                    } else {
                        parser.pos = parser.pos.max(start + 1);
                    }
                }
            }
        }
        Self {
            source,
            definitions,
            entries,
        }
    }
}

fn lines(source: &[u8], range: Range<usize>) -> usize {
    let segment = &source[range.clone()];
    let lf = segment.iter().filter(|&&b| b == b'\n').count();
    if let Some(first) = segment.iter().position(|&b| b == b'\r') {
        lf + segment[first..]
            .iter()
            .enumerate()
            .filter(|&(i, &b)| {
                b == b'\r' && source.get(range.start + first + i + 1) != Some(&b'\n')
            })
            .count()
    } else {
        lf
    }
}

enum Parsed {
    Entry(Entry),
    Definition(Range<usize>, Value),
    Ignored,
}

pub(super) struct Parser<'a> {
    text: &'a [u8],
    pos: usize,
    recovery: Option<usize>,
    recovering_until: usize,
}

impl<'a> Parser<'a> {
    pub fn new(text: &'a [u8], pos: usize) -> Self {
        Self {
            text,
            pos,
            recovery: None,
            recovering_until: 0,
        }
    }

    fn next_entry(&mut self) -> Option<usize> {
        self.recovery = None;
        while let Some(&c) = self.text.get(self.pos) {
            self.pos += 1;
            match c {
                b'@' => {
                    if self.pos >= self.recovering_until {
                        self.recovering_until = 0;
                    }
                    return Some(self.pos - 1);
                }
                b'%' => self.skip_line(),
                _ => {}
            }
        }
        None
    }

    fn skip_line(&mut self) {
        while self
            .text
            .get(self.pos)
            .is_some_and(|c| !matches!(c, b'\n' | b'\r'))
        {
            self.pos += 1;
        }
    }

    fn space(&mut self) {
        while let Some(&c) = self.text.get(self.pos) {
            if c.is_ascii_whitespace() {
                self.pos += 1;
            } else if c == b'%' {
                self.skip_line();
            } else {
                break;
            }
        }
    }

    fn take(&mut self, c: u8) -> bool {
        if self.text.get(self.pos) == Some(&c) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn run(&mut self, predicate: impl Fn(u8) -> bool) -> Range<usize> {
        let start = self.pos;
        while self.text.get(self.pos).copied().is_some_and(&predicate) {
            self.pos += 1;
        }
        start..self.pos
    }

    fn name(&mut self) -> Range<usize> {
        self.run(|c| {
            !c.is_ascii_whitespace()
                && !matches!(
                    c,
                    b',' | b'=' | b'{' | b'}' | b'(' | b')' | b'"' | b'#' | b'%' | b'@'
                )
        })
    }

    fn entry(&mut self, start: usize) -> Option<Parsed> {
        self.space();
        let kind = self.run(|c| c.is_ascii_alphabetic());
        if kind.is_empty() {
            return None;
        }
        let typ = &self.text[kind.clone()];
        let comment = typ.eq_ignore_ascii_case(b"comment");
        let kind_end = self.pos;
        self.space();
        let open = if self.take(b'{') {
            b'{'
        } else if self.take(b'(') {
            b'('
        } else if comment {
            self.pos = kind_end;
            self.skip_line();
            return Some(Parsed::Ignored);
        } else {
            return None;
        };
        let close = if open == b'{' { b'}' } else { b')' };
        if comment {
            self.delimited(open, close)?;
            return Some(Parsed::Ignored);
        }
        self.space();
        if typ.eq_ignore_ascii_case(b"preamble") {
            self.value()?;
            if self.take(b',') {
                self.space();
            }
            return self.take(close).then_some(Parsed::Ignored);
        }
        let key = self.name();
        if key.is_empty() {
            return None;
        }
        self.space();
        if typ.eq_ignore_ascii_case(b"string") {
            if !self.take(b'=') {
                return None;
            }
            let value = self.value()?;
            if self.take(b',') {
                self.space();
            }
            return self.take(close).then_some(Parsed::Definition(key, value));
        }
        let mut fields = [None; FIELD_COUNT];
        while !self.take(close) {
            if !self.take(b',') {
                return None;
            }
            self.space();
            if self.take(close) {
                break;
            }
            let field = self.name();
            if field.is_empty() {
                return None;
            }
            self.space();
            if !self.take(b'=') {
                return None;
            }
            let value = self.value()?;
            if let Some(index) = field_index(&self.text[field]) {
                fields[index] = Some(value);
            }
        }
        Some(Parsed::Entry(Entry {
            key: Span::new(key),
            kind: Span::new(kind),
            raw: Span::new(start..self.pos),
            line: 0,
            fields,
        }))
    }

    fn value(&mut self) -> Option<Value> {
        self.space();
        let start = self.pos;
        let first = self.atom()?;
        self.space();
        if !self.take(b'#') {
            return Some(first);
        }
        let end = loop {
            self.space();
            self.atom()?;
            let end = self.pos;
            self.space();
            if !self.take(b'#') {
                break end;
            }
        };
        Some(Value {
            span: Span::new(start..end),
            form: Form::Expression,
        })
    }

    pub fn next_atom(&mut self) -> Option<Value> {
        self.space();
        let value = self.atom()?;
        self.space();
        self.take(b'#');
        Some(value)
    }

    fn atom(&mut self) -> Option<Value> {
        let range;
        let form;
        if self.take(b'{') {
            range = self.delimited(b'{', b'}')?;
            form = Form::Literal;
        } else if self.take(b'"') {
            range = self.delimited(b'{', b'"')?;
            form = Form::Literal;
        } else {
            range = self.name();
            if range.is_empty() {
                return None;
            }
            form = if self.text[range.clone()].iter().all(u8::is_ascii_digit) {
                Form::Literal
            } else {
                Form::Macro
            };
        }
        Some(Value {
            span: Span::new(range),
            form,
        })
    }

    fn delimited(&mut self, open: u8, close: u8) -> Option<Range<usize>> {
        let start = self.pos;
        let mut nested = 0;
        let mut braces_in_parentheses = 0;
        let mut pos = start;
        while let Some(&c) = self.text.get(pos) {
            if c == close && nested == 0 && braces_in_parentheses == 0 {
                self.pos = pos + 1;
                return Some(start..pos);
            }
            match c {
                b'\\' if pos + 1 < self.text.len() => pos += 1,
                b'{' if open == b'(' => braces_in_parentheses += 1,
                b'}' if open == b'(' && braces_in_parentheses > 0 => braces_in_parentheses -= 1,
                _ if c == open && braces_in_parentheses == 0 => nested += 1,
                b'}' | b')'
                    if nested > 0
                        && (c == b'}' && open == b'{'
                            || c == b')' && open == b'(' && braces_in_parentheses == 0) =>
                {
                    nested -= 1
                }
                b'@' if self.entry_header_at(pos) => {
                    if pos < self.recovering_until {
                        // The earlier parse already failed across this span.
                        // Resynchronize here instead of scanning it repeatedly.
                        self.pos = pos;
                        return None;
                    }
                    if self.recovery.is_none() {
                        self.recovery = Some(pos);
                    }
                }
                _ => {}
            }
            pos += 1;
        }
        self.pos = pos;
        None
    }

    fn entry_header_at(&self, pos: usize) -> bool {
        let mut next = pos + 1;
        while self.text.get(next).is_some_and(u8::is_ascii_alphabetic) {
            next += 1;
        }
        if next == pos + 1 {
            return false;
        }
        while self.text.get(next).is_some_and(u8::is_ascii_whitespace) {
            next += 1;
        }
        matches!(self.text.get(next), Some(b'{' | b'('))
    }
}

fn field_index(name: &[u8]) -> Option<usize> {
    match name.len() {
        4 if name.eq_ignore_ascii_case(b"year") => Some(YEAR),
        5 if name.eq_ignore_ascii_case(b"title") => Some(TITLE),
        6 if name.eq_ignore_ascii_case(b"author") => Some(AUTHOR),
        7 if name.eq_ignore_ascii_case(b"journal") => Some(JOURNAL),
        8 if name.eq_ignore_ascii_case(b"crossref") => Some(CROSSREF),
        9 if name.eq_ignore_ascii_case(b"booktitle") => Some(BOOKTITLE),
        12 if name.eq_ignore_ascii_case(b"howpublished") => Some(HOWPUBLISHED),
        _ => None,
    }
}
