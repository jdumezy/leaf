mod normalize;
mod parse;
mod search;

use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;

use normalize::clean;
use parse::{
    AUTHOR, BOOKTITLE, CROSSREF, Entry, File, Form, JOURNAL, ParsedFile, Parser, TITLE, Value, YEAR,
};
use search::{Builder, Catalog};

/// Bibliography index. Files are parsed by `set_file` on the caller's thread;
/// the search catalog (resolved fields and inverted index over all files) is
/// then rebuilt on a background thread, so neither `set_file` nor the first
/// keystroke of a search pays for it unless the search arrives before the
/// build is done (then it waits for that build only).
pub struct LeafBibIndex {
    shared: Arc<Shared>,
}

struct Shared {
    state: Mutex<State>,
    ready: Condvar,
    /// Mirror of `State::generation`, read by the builder to abandon stale work.
    generation: AtomicU64,
}

struct State {
    files: Vec<Arc<File>>,
    /// Incremented by every change of `files`.
    generation: u64,
    /// The catalog of generation `built`.
    catalog: Option<Arc<Catalog>>,
    built: u64,
    building: bool,
    closed: bool,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn changed(self: &Arc<Self>, mut state: MutexGuard<'_, State>) {
        state.generation += 1;
        self.generation.store(state.generation, Relaxed);
        // A stale catalog can never be served again: release its memory now.
        state.catalog = None;
        if !state.building && !state.closed {
            let shared = Arc::clone(self);
            state.building = thread::Builder::new()
                .name("leaf-bib-index".into())
                .spawn(move || shared.build_loop())
                .is_ok();
        }
    }

    fn build_loop(&self) {
        loop {
            let (files, generation) = {
                let mut state = self.lock();
                if state.closed || (state.built == state.generation && state.catalog.is_some()) {
                    state.building = false;
                    self.ready.notify_all();
                    return;
                }
                (state.files.clone(), state.generation)
            };
            let stale = || self.generation.load(Relaxed) != generation;
            let catalog = build_catalog(files, &stale);
            let mut state = self.lock();
            if let Some(catalog) = catalog
                && state.generation == generation
            {
                state.catalog = Some(Arc::new(catalog));
                state.built = generation;
                self.ready.notify_all();
            }
        }
    }

    /// The catalog of the current files, waiting for (or doing) its build.
    fn catalog(&self) -> Arc<Catalog> {
        let mut state = self.lock();
        loop {
            if state.built == state.generation
                && let Some(catalog) = &state.catalog
            {
                return Arc::clone(catalog);
            }
            if state.building {
                state = self.ready.wait(state).unwrap_or_else(|e| e.into_inner());
                continue;
            }
            // No builder thread (it could not be spawned): build here.
            let (files, generation) = (state.files.clone(), state.generation);
            state.building = true;
            drop(state);
            let catalog = build_catalog(files, &|| false).map(Arc::new);
            state = self.lock();
            state.building = false;
            self.ready.notify_all();
            if state.generation == generation
                && let Some(catalog) = catalog
            {
                state.catalog = Some(Arc::clone(&catalog));
                state.built = generation;
                return catalog;
            }
        }
    }
}

impl LeafBibIndex {
    pub(crate) fn new() -> Self {
        let empty = build_catalog(Vec::new(), &|| false).map(Arc::new);
        Self {
            shared: Arc::new(Shared {
                state: Mutex::new(State {
                    files: Vec::new(),
                    generation: 0,
                    catalog: empty,
                    built: 0,
                    building: false,
                    closed: false,
                }),
                ready: Condvar::new(),
                generation: AtomicU64::new(0),
            }),
        }
    }

    pub(crate) fn set_file(&self, path: String, contents: &[u8]) {
        self.install(path, Cow::Borrowed(contents));
    }

    pub(crate) fn load_file(&self, path: String) {
        if let Ok(bytes) = std::fs::read(&path) {
            self.install(path, Cow::Owned(bytes));
        }
    }

    fn install(&self, path: String, contents: Cow<'_, [u8]>) {
        let file = Arc::new(File {
            path,
            parsed: ParsedFile::shared(contents),
        });
        let mut state = self.shared.lock();
        if let Some(existing) = state.files.iter_mut().find(|f| f.path == file.path) {
            if Arc::ptr_eq(&existing.parsed, &file.parsed) {
                return;
            }
            *existing = file;
        } else {
            state.files.push(file);
        }
        self.shared.changed(state);
    }

    pub(crate) fn remove_file(&self, path: &str) {
        let mut state = self.shared.lock();
        if let Some(index) = state.files.iter().position(|f| f.path == path) {
            state.files.remove(index);
            self.shared.changed(state);
        }
    }

    pub(crate) fn count(&self) -> usize {
        let state = self.shared.lock();
        state.files.iter().map(|file| file.entries.len()).sum()
    }

    /// Wait until the catalog of the current files is built.
    #[cfg(test)]
    pub(crate) fn wait_ready(&self) -> usize {
        self.shared.catalog().len()
    }

    pub(crate) fn search(&self, query: &str, limit: u32) -> String {
        if limit == 0 {
            return "[]".into();
        }
        self.shared.catalog().search(query, limit as usize)
    }

    pub(crate) fn entry_source(&self, key: &str) -> Option<String> {
        let files = self.shared.lock().files.clone();
        let mut insensitive = None;
        for file in files.iter().rev() {
            for entry in &file.entries {
                let entry_key = entry.key.get(&file.source);
                if entry_key == key {
                    return Some(entry.raw.get(&file.source).to_owned());
                }
                if insensitive.is_none() && entry_key.eq_ignore_ascii_case(key) {
                    insensitive = Some(entry.raw.get(&file.source));
                }
            }
        }
        insensitive.map(str::to_owned)
    }
}

impl Drop for LeafBibIndex {
    fn drop(&mut self) {
        let mut state = self.shared.lock();
        state.closed = true;
        state.generation += 1;
        self.shared.generation.store(state.generation, Relaxed);
    }
}

struct Macros<'a> {
    definitions: HashMap<String, (&'a str, Value)>,
    expanded: HashMap<String, [Arc<str>; 2]>,
    active: Vec<String>,
}

impl<'a> Macros<'a> {
    fn new(files: &'a [Arc<File>]) -> Self {
        let mut definitions = HashMap::new();
        for file in files {
            for (name, value) in &file.definitions {
                definitions.insert(
                    name.get(&file.source).to_ascii_lowercase(),
                    (file.source.as_str(), *value),
                );
            }
        }
        Self {
            definitions,
            expanded: HashMap::new(),
            active: Vec::new(),
        }
    }

    fn field(&mut self, source: &'a str, value: Value) -> Option<Arc<str>> {
        if matches!(value.form, Form::Macro) {
            self.lookup(value.raw(source), true)
        } else {
            self.expand(source, value)
                .map(|value| Arc::from(clean(&value).as_ref()))
        }
    }

    fn expand(&mut self, source: &'a str, value: Value) -> Option<Cow<'a, str>> {
        match value.form {
            Form::Literal => Some(Cow::Borrowed(value.raw(source))),
            Form::Macro => self
                .lookup(value.raw(source), false)
                .map(|s| Cow::Owned(s.to_string())),
            Form::Expression => {
                let mut parser = Parser::new(value.raw(source).as_bytes(), 0);
                let mut out = String::new();
                let source = value.raw(source);
                // Bound expansion of recursive and exponentially growing definitions.
                while let Some(atom) = parser.next_atom() {
                    let raw = atom.raw(source);
                    if matches!(atom.form, Form::Macro) {
                        let expanded = self.lookup(raw, false)?;
                        if expanded.len() > (1024 * 1024usize).saturating_sub(out.len()) {
                            return None;
                        }
                        out.push_str(&expanded);
                    } else {
                        out.push_str(raw);
                    }
                }
                Some(Cow::Owned(out))
            }
        }
    }

    fn lookup(&mut self, raw: &'a str, cleaned: bool) -> Option<Arc<str>> {
        let key = lowercase(raw);
        if let Some(value) = self.expanded.get(key.as_ref()) {
            return Some(value[usize::from(cleaned)].clone());
        }
        let value = if let Some(&(source, definition)) = self.definitions.get(key.as_ref()) {
            if self.active.len() == 64 || self.active.iter().any(|name| name == key.as_ref()) {
                return None;
            }
            self.active.push(key.to_string());
            let expansion = self.expand(source, definition);
            self.active.pop();
            expansion?
        } else {
            Cow::Borrowed(match key.as_ref() {
                "jan" => "January",
                "feb" => "February",
                "mar" => "March",
                "apr" => "April",
                "may" => "May",
                "jun" => "June",
                "jul" => "July",
                "aug" => "August",
                "sep" => "September",
                "oct" => "October",
                "nov" => "November",
                "dec" => "December",
                _ => raw,
            })
        };
        if self.definitions.contains_key(key.as_ref()) {
            let raw: Arc<str> = Arc::from(value.as_ref());
            let clean = clean(&value);
            let plain = if clean == value {
                raw.clone()
            } else {
                Arc::from(clean.as_ref())
            };
            let both = [raw, plain];
            let result = both[usize::from(cleaned)].clone();
            self.expanded.insert(key.into_owned(), both);
            Some(result)
        } else if cleaned {
            Some(Arc::from(clean(&value).as_ref()))
        } else {
            Some(Arc::from(value.as_ref()))
        }
    }
}

fn lowercase(text: &str) -> Cow<'_, str> {
    if text.bytes().any(|c| c.is_ascii_uppercase()) {
        Cow::Owned(text.to_ascii_lowercase())
    } else {
        Cow::Borrowed(text)
    }
}

type Fields = [Option<Arc<str>>; CROSSREF];

struct Record<'a> {
    file_index: usize,
    entry_index: usize,
    file: &'a File,
    entry: &'a Entry,
    parent: Option<usize>,
}

/// Resolve every entry and index it. Returns None if `stale` reports that the
/// files changed meanwhile (the result would be thrown away).
fn build_catalog(files: Vec<Arc<File>>, stale: &dyn Fn() -> bool) -> Option<Catalog> {
    let catalog = {
        let mut macros = Macros::new(&files);
        let count = files.iter().map(|f| f.entries.len()).sum();
        let mut records = Vec::with_capacity(count);
        let mut has_crossrefs = false;
        for (file_index, file) in files.iter().enumerate() {
            for (entry_index, entry) in file.entries.iter().enumerate() {
                has_crossrefs |= entry.fields[CROSSREF].is_some();
                records.push(Record {
                    file_index,
                    entry_index,
                    file,
                    entry,
                    parent: None,
                });
            }
        }
        // A key defined several times (the same entry in crypto.bib and
        // crypto_crossref.bib, or a copy in a local .bib) is listed once. As
        // in `entry_source`, the last file wins, then the first entry in it.
        let mut winners: HashMap<Cow<'_, str>, usize> = HashMap::with_capacity(count);
        let mut first_of_file = 0;
        let mut ranges = Vec::with_capacity(files.len());
        for file in files.iter() {
            ranges.push(first_of_file..first_of_file + file.entries.len());
            first_of_file += file.entries.len();
        }
        for range in ranges.into_iter().rev() {
            for i in range {
                let r = &records[i];
                winners
                    .entry(lowercase(r.entry.key.get(&r.file.source)))
                    .or_insert(i);
            }
        }
        if has_crossrefs {
            for record in &mut records {
                if let Some(value) =
                    record.entry.fields[CROSSREF].and_then(|v| macros.field(&record.file.source, v))
                {
                    record.parent = winners.get(lowercase(&value).as_ref()).copied();
                }
            }
        }
        let mut builder = Builder::with_capacity(winners.len());
        let mut inherited = HashMap::new();
        let mut chain = Vec::new();
        let mut visiting = vec![false; count];
        for (i, record) in records.iter().enumerate() {
            if i % 4096 == 0 && stale() {
                return None;
            }
            let key = record.entry.key.get(&record.file.source);
            if winners.get(lowercase(key).as_ref()) != Some(&i) {
                continue;
            }
            let mut fields = local_fields(record, &mut macros);
            if let Some(parent) = record.parent {
                let parent_fields = ancestor_fields(
                    parent,
                    &records,
                    &mut macros,
                    &mut inherited,
                    &mut chain,
                    &mut visiting,
                );
                inherit(record, &mut fields, parent_fields);
            }
            let [title, author, year, booktitle, journal, howpublished] = fields;
            builder.push(
                record.file_index,
                record.entry_index,
                key,
                [title, author, booktitle.or(journal).or(howpublished), year],
            );
        }
        if stale() {
            return None;
        }
        builder
    };
    Some(catalog.finish(files))
}

fn local_fields<'a>(record: &Record<'a>, macros: &mut Macros<'a>) -> Fields {
    std::array::from_fn(|i| {
        record.entry.fields[i].and_then(|value| macros.field(&record.file.source, value))
    })
}

fn inherit(record: &Record<'_>, fields: &mut Fields, parent: &Fields) {
    for i in [TITLE, AUTHOR, YEAR] {
        if fields[i].is_none() {
            fields[i] = parent[i].clone();
        }
    }
    if fields[BOOKTITLE].is_none() && fields[JOURNAL].is_none() {
        fields[BOOKTITLE] = parent[BOOKTITLE].clone();
        fields[JOURNAL] = parent[JOURNAL].clone();
        let kind = record.entry.kind.get(&record.file.source);
        if fields[BOOKTITLE].is_none()
            && fields[JOURNAL].is_none()
            && ["inproceedings", "conference", "incollection", "inbook"]
                .iter()
                .any(|t| kind.eq_ignore_ascii_case(t))
        {
            fields[BOOKTITLE] = parent[TITLE].clone();
        }
    }
}

fn ancestor_fields<'a, 'cache>(
    start: usize,
    records: &[Record<'a>],
    macros: &mut Macros<'a>,
    cached: &'cache mut HashMap<usize, Fields>,
    chain: &mut Vec<usize>,
    visiting: &mut [bool],
) -> &'cache Fields {
    let mut cursor = Some(start);
    while let Some(i) = cursor {
        if cached.contains_key(&i) || visiting[i] {
            break;
        }
        visiting[i] = true;
        chain.push(i);
        cursor = records[i].parent;
    }
    while let Some(i) = chain.pop() {
        visiting[i] = false;
        let record = &records[i];
        let mut fields = local_fields(record, macros);
        if let Some(parent) = record.parent.and_then(|key| cached.get(&key)) {
            inherit(record, &mut fields, parent);
        }
        cached.insert(i, fields);
    }
    cached.entry(start).or_default()
}
