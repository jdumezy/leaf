//! One page of a PDF as a PDF of its own: the page with everything it reaches (content,
//! fonts, images, graphics states, annotations), for sending Leaf just the page that changed
//! instead of a PDF of every page before it.
//!
//! Scope: PDFs with a classic cross-reference table (the engine turns object streams off, see
//! the Lua script). Anything else is an error and the caller sends the whole PDF instead.
//! Internal links can't point into a one-page PDF: they are taken out of the page and returned
//! as `Link`s (with the target page when this PDF knows it, else the destination's name) for
//! Leaf to point at its own pages.

use std::collections::HashMap;

#[derive(Clone, Debug, PartialEq)]
pub enum Obj {
    Null,
    /// true, false and any other bare keyword, as written.
    Word(Vec<u8>),
    /// A number as written, and its value.
    Num(Vec<u8>, f64),
    /// A name as written, with its slash (e.g. b"/Type").
    Name(Vec<u8>),
    /// A string as written, with its delimiters.
    Str(Vec<u8>),
    Ref(u32, u16),
    Array(Vec<Obj>),
    Dict(Vec<(Vec<u8>, Obj)>),
}

impl Obj {
    pub fn get(&self, key: &[u8]) -> Option<&Obj> {
        match self {
            Obj::Dict(d) => d.iter().find(|(k, _)| &k[1..] == key).map(|(_, v)| v),
            _ => None,
        }
    }

    fn is_name(&self, name: &[u8]) -> bool {
        matches!(self, Obj::Name(n) if &n[1..] == name)
    }

    fn num(&self) -> Option<f64> {
        match self {
            Obj::Num(_, v) => Some(*v),
            _ => None,
        }
    }
}

/// An indirect object: its value and, for a stream, the raw (still encoded) data.
#[derive(Clone, Debug)]
struct Indirect {
    value: Obj,
    stream: Option<(usize, usize)>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Target {
    /// A page of this PDF (1-based) and, when the destination gives it, a point on it.
    Page { page: u32, x: Option<f64>, y: Option<f64> },
    /// A named destination this PDF doesn't define (yet): Leaf looks it up in the PDF it shows.
    Name(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Link {
    /// Annotation rectangle in the page's coordinates: x0, y0, x1, y1.
    pub rect: [f64; 4],
    pub target: Target,
}

pub struct Page {
    pub pdf: Vec<u8>,
    pub links: Vec<Link>,
    /// Pages in the source PDF.
    pub source_pages: usize,
}

// ---------------------------------------------------------------------------------------
// Lexer and parser

fn is_white(c: u8) -> bool {
    matches!(c, 0 | 9 | 10 | 12 | 13 | 32)
}

fn is_delim(c: u8) -> bool {
    matches!(c, b'(' | b')' | b'<' | b'>' | b'[' | b']' | b'{' | b'}' | b'/' | b'%')
}

struct Lexer<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> Lexer<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.b.len() {
            let c = self.b[self.pos];
            if is_white(c) {
                self.pos += 1;
            } else if c == b'%' {
                while self.pos < self.b.len() && self.b[self.pos] != b'\n' && self.b[self.pos] != b'\r' {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    /// A run of regular characters (number or keyword).
    fn regular(&mut self) -> &'a [u8] {
        let start = self.pos;
        while self.pos < self.b.len() && !is_white(self.b[self.pos]) && !is_delim(self.b[self.pos]) {
            self.pos += 1;
        }
        &self.b[start..self.pos]
    }

    fn peek_keyword(&mut self) -> &'a [u8] {
        let save = self.pos;
        self.skip_ws();
        let w = self.regular();
        self.pos = save;
        w
    }

    fn object(&mut self, depth: usize) -> Result<Obj, String> {
        if depth > 64 {
            return Err("objects nested too deeply".into());
        }
        self.skip_ws();
        let Some(&c) = self.b.get(self.pos) else {
            return Err("unexpected end of file".into());
        };
        match c {
            b'/' => {
                let start = self.pos;
                self.pos += 1;
                self.regular();
                Ok(Obj::Name(self.b[start..self.pos].to_vec()))
            }
            b'(' => {
                let start = self.pos;
                let mut nest = 0usize;
                while self.pos < self.b.len() {
                    match self.b[self.pos] {
                        b'\\' => self.pos += 1,
                        b'(' => nest += 1,
                        b')' => {
                            nest -= 1;
                            if nest == 0 {
                                self.pos += 1;
                                return Ok(Obj::Str(self.b[start..self.pos].to_vec()));
                            }
                        }
                        _ => {}
                    }
                    self.pos += 1;
                }
                Err("unterminated string".into())
            }
            b'<' if self.b.get(self.pos + 1) == Some(&b'<') => {
                self.pos += 2;
                let mut entries = Vec::new();
                loop {
                    self.skip_ws();
                    if self.b.get(self.pos..self.pos + 2) == Some(b">>") {
                        self.pos += 2;
                        return Ok(Obj::Dict(entries));
                    }
                    let key = match self.object(depth + 1)? {
                        Obj::Name(n) => n,
                        _ => return Err("dictionary key is not a name".into()),
                    };
                    let value = self.object(depth + 1)?;
                    entries.push((key, value));
                }
            }
            b'<' => {
                let start = self.pos;
                while self.pos < self.b.len() && self.b[self.pos] != b'>' {
                    self.pos += 1;
                }
                self.pos += 1;
                Ok(Obj::Str(self.b[start..self.pos.min(self.b.len())].to_vec()))
            }
            b'[' => {
                self.pos += 1;
                let mut items = Vec::new();
                loop {
                    self.skip_ws();
                    if self.b.get(self.pos) == Some(&b']') {
                        self.pos += 1;
                        return Ok(Obj::Array(items));
                    }
                    if self.pos >= self.b.len() {
                        return Err("unterminated array".into());
                    }
                    items.push(self.object(depth + 1)?);
                }
            }
            _ => {
                let w = self.regular();
                if w.is_empty() {
                    return Err(format!("unexpected byte {c:#x} at {}", self.pos));
                }
                if let Some(n) = parse_num(w) {
                    // "n g R" is a reference.
                    if w.iter().all(|c| c.is_ascii_digit()) {
                        let save = self.pos;
                        self.skip_ws();
                        let g = self.regular();
                        if !g.is_empty() && g.iter().all(|c| c.is_ascii_digit()) {
                            self.skip_ws();
                            if self.regular() == b"R" {
                                return Ok(Obj::Ref(n as u32, parse_num(g).unwrap_or(0.0) as u16));
                            }
                        }
                        self.pos = save;
                    }
                    return Ok(Obj::Num(w.to_vec(), n));
                }
                if w == b"null" {
                    return Ok(Obj::Null);
                }
                Ok(Obj::Word(w.to_vec()))
            }
        }
    }
}

fn parse_num(w: &[u8]) -> Option<f64> {
    let s = std::str::from_utf8(w).ok()?;
    if s.is_empty()
        || !s
            .bytes()
            .all(|c| c.is_ascii_digit() || c == b'.' || c == b'-' || c == b'+')
    {
        return None;
    }
    s.parse::<f64>().ok()
}

/// Bytes of a PDF string object (literal or hex), escapes resolved.
pub fn string_bytes(raw: &[u8]) -> Vec<u8> {
    if raw.first() == Some(&b'<') {
        let hex: Vec<u8> = raw[1..raw.len().saturating_sub(1)]
            .iter()
            .copied()
            .filter(|c| c.is_ascii_hexdigit())
            .collect();
        let val = |c: u8| (c as char).to_digit(16).unwrap_or(0) as u8;
        return hex
            .chunks(2)
            .map(|p| (val(p[0]) << 4) | p.get(1).map_or(0, |&c| val(c)))
            .collect();
    }
    let inner = &raw[1.min(raw.len())..raw.len().saturating_sub(1)];
    let mut out = Vec::with_capacity(inner.len());
    let mut i = 0;
    while i < inner.len() {
        let c = inner[i];
        if c != b'\\' {
            out.push(c);
            i += 1;
            continue;
        }
        i += 1;
        let Some(&e) = inner.get(i) else { break };
        match e {
            b'n' => out.push(b'\n'),
            b'r' => out.push(b'\r'),
            b't' => out.push(b'\t'),
            b'b' => out.push(8),
            b'f' => out.push(12),
            b'\r' => {
                if inner.get(i + 1) == Some(&b'\n') {
                    i += 1;
                }
            }
            b'\n' => {}
            b'0'..=b'7' => {
                let mut v = 0u32;
                let mut k = 0;
                while k < 3 && i < inner.len() && (b'0'..=b'7').contains(&inner[i]) {
                    v = v * 8 + (inner[i] - b'0') as u32;
                    i += 1;
                    k += 1;
                }
                out.push(v as u8);
                continue;
            }
            other => out.push(other),
        }
        i += 1;
    }
    out
}

/// Text of a destination name (string bytes, UTF-16BE with a BOM, or a name's characters).
fn name_text(o: &Obj) -> Option<String> {
    match o {
        Obj::Str(raw) => {
            let b = string_bytes(raw);
            if b.starts_with(&[0xFE, 0xFF]) {
                let units: Vec<u16> = b[2..]
                    .chunks(2)
                    .map(|p| u16::from_be_bytes([p[0], *p.get(1).unwrap_or(&0)]))
                    .collect();
                Some(String::from_utf16_lossy(&units))
            } else {
                Some(String::from_utf8_lossy(&b).into_owned())
            }
        }
        Obj::Name(n) => {
            // #xx escapes in names
            let mut out = Vec::new();
            let mut i = 1;
            while i < n.len() {
                if n[i] == b'#' && i + 2 < n.len() + 1 {
                    if let Ok(v) =
                        u8::from_str_radix(std::str::from_utf8(&n[i + 1..(i + 3).min(n.len())]).unwrap_or(""), 16)
                    {
                        out.push(v);
                        i += 3;
                        continue;
                    }
                }
                out.push(n[i]);
                i += 1;
            }
            Some(String::from_utf8_lossy(&out).into_owned())
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------------------
// Document access

pub struct Doc<'a> {
    b: &'a [u8],
    /// Object number -> byte offset (in-use entries of the cross-reference table).
    xref: HashMap<u32, usize>,
    trailer: Obj,
    cache: HashMap<u32, Indirect>,
    version: Vec<u8>,
}

fn find_last(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.len() > hay.len() {
        return None;
    }
    (0..=hay.len() - needle.len())
        .rev()
        .find(|&i| &hay[i..i + needle.len()] == needle)
}

impl<'a> Doc<'a> {
    pub fn open(b: &'a [u8]) -> Result<Doc<'a>, String> {
        if !b.starts_with(b"%PDF-") {
            return Err("not a PDF".into());
        }
        let version = b[5..]
            .iter()
            .take_while(|c| c.is_ascii_digit() || **c == b'.')
            .copied()
            .collect::<Vec<u8>>();
        let tail = &b[b.len().saturating_sub(1024)..];
        let sx = find_last(tail, b"startxref").ok_or("no startxref")? + b.len().saturating_sub(1024);
        let mut lx = Lexer { b, pos: sx + 9 };
        lx.skip_ws();
        let mut off = parse_num(lx.regular()).ok_or("bad startxref")? as usize;
        let mut doc = Doc {
            b,
            xref: HashMap::new(),
            trailer: Obj::Null,
            cache: HashMap::new(),
            version,
        };
        let mut first = true;
        let mut guard = 0;
        loop {
            guard += 1;
            if guard > 32 {
                return Err("too many cross-reference sections".into());
            }
            let trailer = doc.read_xref_section(off)?;
            let prev = trailer.get(b"Prev").and_then(|p| p.num());
            if first {
                doc.trailer = trailer;
                first = false;
            }
            match prev {
                Some(p) => off = p as usize,
                None => break,
            }
        }
        Ok(doc)
    }

    /// Classic table at `off`; later sections (read first) win. Returns the trailer.
    fn read_xref_section(&mut self, off: usize) -> Result<Obj, String> {
        let mut lx = Lexer { b: self.b, pos: off };
        lx.skip_ws();
        if lx.regular() != b"xref" {
            return Err("cross-reference stream (object streams are not supported)".into());
        }
        loop {
            lx.skip_ws();
            let w = lx.regular();
            if w == b"trailer" {
                return lx.object(0);
            }
            let start = parse_num(w).ok_or("bad xref subsection")? as u32;
            lx.skip_ws();
            let count = parse_num(lx.regular()).ok_or("bad xref subsection")? as u32;
            for i in 0..count {
                lx.skip_ws();
                let o = parse_num(lx.regular()).ok_or("bad xref entry")? as usize;
                lx.skip_ws();
                lx.regular();
                lx.skip_ws();
                let kind = lx.regular();
                if kind == b"n" && o > 0 {
                    self.xref.entry(start + i).or_insert(o);
                }
            }
        }
    }

    fn fetch(&mut self, num: u32) -> Result<Indirect, String> {
        if let Some(o) = self.cache.get(&num) {
            return Ok(o.clone());
        }
        let off = *self.xref.get(&num).ok_or_else(|| format!("object {num} missing"))?;
        let mut lx = Lexer { b: self.b, pos: off };
        lx.skip_ws();
        let n = parse_num(lx.regular()).ok_or("bad object header")? as u32;
        lx.skip_ws();
        lx.regular();
        lx.skip_ws();
        if n != num || lx.regular() != b"obj" {
            return Err(format!("object {num} not at its offset"));
        }
        let value = lx.object(0)?;
        let mut stream = None;
        if matches!(value, Obj::Dict(_)) && lx.peek_keyword() == b"stream" {
            lx.skip_ws();
            lx.regular();
            if self.b.get(lx.pos) == Some(&b'\r') {
                lx.pos += 1;
            }
            if self.b.get(lx.pos) == Some(&b'\n') {
                lx.pos += 1;
            }
            let start = lx.pos;
            let len = match value.get(b"Length") {
                Some(Obj::Num(_, v)) => Some(*v as usize),
                Some(Obj::Ref(r, _)) => {
                    let r = *r;
                    self.fetch(r).ok().and_then(|o| o.value.num()).map(|v| v as usize)
                }
                _ => None,
            };
            let ok = |end: usize| {
                let mut p = end;
                while p < self.b.len() && is_white(self.b[p]) {
                    p += 1;
                }
                self.b.get(p..p + 9) == Some(b"endstream")
            };
            let end = match len {
                Some(l) if start + l <= self.b.len() && ok(start + l) => start + l,
                _ => {
                    // Length missing or wrong: up to the next "endstream".
                    let rel = self.b[start..]
                        .windows(9)
                        .position(|w| w == b"endstream")
                        .ok_or("unterminated stream")?;
                    let mut e = start + rel;
                    if e > start && self.b[e - 1] == b'\n' {
                        e -= 1;
                    }
                    if e > start && self.b[e - 1] == b'\r' {
                        e -= 1;
                    }
                    e
                }
            };
            stream = Some((start, end));
        }
        let o = Indirect { value, stream };
        self.cache.insert(num, o.clone());
        Ok(o)
    }

    fn resolve(&mut self, o: &Obj) -> Result<Obj, String> {
        match o {
            Obj::Ref(n, _) => Ok(self.fetch(*n)?.value),
            other => Ok(other.clone()),
        }
    }

    fn catalog(&mut self) -> Result<Obj, String> {
        let root = self.trailer.get(b"Root").cloned().ok_or("no /Root")?;
        self.resolve(&root)
    }

    /// Page object numbers in order, with the attributes each inherits from its ancestors.
    fn pages(&mut self) -> Result<Vec<(u32, Vec<(Vec<u8>, Obj)>)>, String> {
        let cat = self.catalog()?;
        let Some(Obj::Ref(root, _)) = cat.get(b"Pages").cloned() else {
            return Err("no page tree".into());
        };
        let mut out = Vec::new();
        let mut stack = vec![(root, Vec::<(Vec<u8>, Obj)>::new(), 0usize)];
        let mut seen = std::collections::HashSet::new();
        while let Some((num, inherited, depth)) = stack.pop() {
            if depth > 64 || !seen.insert(num) {
                return Err("page tree loop".into());
            }
            let node = self.fetch(num)?.value;
            let mut inh = inherited.clone();
            for key in [&b"/Resources"[..], b"/MediaBox", b"/CropBox", b"/Rotate"] {
                if let Some(v) = node.get(&key[1..]) {
                    inh.retain(|(k, _)| k != key);
                    inh.push((key.to_vec(), v.clone()));
                }
            }
            if node.get(b"Type").is_some_and(|t| t.is_name(b"Pages")) || node.get(b"Kids").is_some() {
                let kids = match node.get(b"Kids").cloned() {
                    Some(k) => self.resolve(&k)?,
                    None => Obj::Array(vec![]),
                };
                if let Obj::Array(k) = kids {
                    for kid in k.iter().rev() {
                        if let Obj::Ref(n, _) = kid {
                            stack.push((*n, inh.clone(), depth + 1));
                        }
                    }
                }
            } else {
                out.push((num, inh));
            }
        }
        Ok(out)
    }

    /// Named destinations (name tree under /Names /Dests, and the older /Dests dictionary).
    fn named_dests(&mut self) -> HashMap<String, Obj> {
        let mut out = HashMap::new();
        let Ok(cat) = self.catalog() else { return out };
        if let Some(d) = cat.get(b"Dests").cloned() {
            if let Ok(Obj::Dict(entries)) = self.resolve(&d) {
                for (k, v) in entries {
                    if let Some(name) = name_text(&Obj::Name(k)) {
                        out.insert(name, v);
                    }
                }
            }
        }
        let names = cat.get(b"Names").cloned().and_then(|n| self.resolve(&n).ok());
        if let Some(tree) = names.and_then(|n| n.get(b"Dests").cloned()) {
            let mut stack = vec![(tree, 0)];
            let mut visited = 0;
            while let Some((node, depth)) = stack.pop() {
                visited += 1;
                if depth > 32 || visited > 100_000 {
                    break;
                }
                let Ok(node) = self.resolve(&node) else { continue };
                if let Some(Obj::Array(pairs)) = node.get(b"Names").cloned().and_then(|n| self.resolve(&n).ok()) {
                    for p in pairs.chunks(2) {
                        if let (Some(k), Some(v)) = (name_text(&p[0]), p.get(1)) {
                            out.insert(k, v.clone());
                        }
                    }
                }
                if let Some(Obj::Array(kids)) = node.get(b"Kids").cloned().and_then(|n| self.resolve(&n).ok()) {
                    for k in kids {
                        stack.push((k, depth + 1));
                    }
                }
            }
        }
        out
    }
}

// ---------------------------------------------------------------------------------------
// Writing

fn write_obj(out: &mut Vec<u8>, o: &Obj, map: &HashMap<u32, u32>) {
    match o {
        Obj::Null => out.extend_from_slice(b"null"),
        Obj::Word(w) | Obj::Num(w, _) | Obj::Name(w) | Obj::Str(w) => out.extend_from_slice(w),
        Obj::Ref(n, _) => match map.get(n) {
            Some(m) => out.extend_from_slice(format!("{m} 0 R").as_bytes()),
            None => out.extend_from_slice(b"null"),
        },
        Obj::Array(items) => {
            out.push(b'[');
            for (i, it) in items.iter().enumerate() {
                if i > 0 {
                    out.push(b' ');
                }
                write_obj(out, it, map);
            }
            out.push(b']');
        }
        Obj::Dict(entries) => {
            out.extend_from_slice(b"<<");
            for (k, v) in entries {
                out.extend_from_slice(k);
                out.push(b' ');
                write_obj(out, v, map);
                out.push(b' ');
            }
            out.extend_from_slice(b">>");
        }
    }
}

fn refs(o: &Obj, acc: &mut Vec<u32>) {
    match o {
        Obj::Ref(n, _) => acc.push(*n),
        Obj::Array(items) => items.iter().for_each(|i| refs(i, acc)),
        Obj::Dict(entries) => entries.iter().for_each(|(_, v)| refs(v, acc)),
        _ => {}
    }
}

fn dict_without(o: &Obj, keys: &[&[u8]]) -> Obj {
    match o {
        Obj::Dict(entries) => Obj::Dict(
            entries
                .iter()
                .filter(|(k, _)| !keys.contains(&&k[1..]))
                .cloned()
                .collect(),
        ),
        other => other.clone(),
    }
}

fn rect(o: Option<&Obj>) -> Option<[f64; 4]> {
    let Some(Obj::Array(a)) = o else { return None };
    if a.len() != 4 {
        return None;
    }
    let v: Vec<f64> = a.iter().filter_map(|x| x.num()).collect();
    (v.len() == 4).then(|| [v[0].min(v[2]), v[1].min(v[3]), v[0].max(v[2]), v[1].max(v[3])])
}

/// Where named destinations lead in a complete PDF: name -> (1-based page, x, y).
pub type Dests = HashMap<String, (u32, Option<f64>, Option<f64>)>;

/// An explicit destination array [page /XYZ left top zoom] (or /Fit…) as (1-based page, x, y).
fn explicit_dest(a: &[Obj], page_index: &HashMap<u32, u32>) -> Option<(u32, Option<f64>, Option<f64>)> {
    let Some(Obj::Ref(p, _)) = a.first() else { return None };
    let page = *page_index.get(p)?;
    let (x, y) = match a.get(1) {
        Some(m) if m.is_name(b"XYZ") => (a.get(2).and_then(|v| v.num()), a.get(3).and_then(|v| v.num())),
        Some(m) if m.is_name(b"FitH") || m.is_name(b"FitBH") => (None, a.get(2).and_then(|v| v.num())),
        Some(m) if m.is_name(b"FitR") => (a.get(2).and_then(|v| v.num()), a.get(5).and_then(|v| v.num())),
        _ => (None, None),
    };
    Some((page, x, y))
}

/// The named destinations of a complete PDF and where they lead.
pub fn destinations(pdf: &[u8]) -> Result<Dests, String> {
    let mut doc = Doc::open(pdf)?;
    let pages = doc.pages()?;
    let page_index: HashMap<u32, u32> = pages.iter().enumerate().map(|(k, (n, _))| (*n, k as u32 + 1)).collect();
    let mut out = Dests::new();
    for (name, v) in doc.named_dests() {
        let Ok(mut d) = doc.resolve(&v) else { continue };
        if let Some(inner) = d.get(b"D").cloned() {
            let Ok(inner) = doc.resolve(&inner) else { continue };
            d = inner;
        }
        if let Obj::Array(a) = &d {
            if let Some(t) = explicit_dest(a, &page_index) {
                out.insert(name, t);
            }
        }
    }
    Ok(out)
}

/// The page with index `index` (0-based; None: the last page) as a one-page PDF. Internal
/// links get an explicit destination with the target's page *number* (0-based, as in a remote
/// GoTo; the one-page PDF has no other pages to refer to), which Leaf's viewer resolves in the
/// complete document. Names this PDF doesn't define yet are looked up in `known` (the
/// destinations of the last complete PDF). `supplement` gives objects the PDF reserved but
/// never wrote (PGF writes its graphics-state, pattern and colour-space dictionaries only at
/// the end of the document), as object number -> the object's text.
pub fn extract(
    pdf: &[u8],
    index: Option<usize>,
    known: &Dests,
    supplement: &HashMap<u32, Vec<u8>>,
) -> Result<Page, String> {
    let mut doc = Doc::open(pdf)?;
    let pages = doc.pages()?;
    let i = index.unwrap_or(pages.len().saturating_sub(1));
    let (page_num, inherited) = pages.get(i).cloned().ok_or("no such page")?;
    let page_index: HashMap<u32, u32> = pages.iter().enumerate().map(|(k, (n, _))| (*n, k as u32 + 1)).collect();
    let page = doc.fetch(page_num)?.value;
    let Obj::Dict(entries) = &page else {
        return Err("page is not a dictionary".into());
    };

    // Internal links: resolve their destinations, take them out of the page.
    let mut links = Vec::new();
    let mut named: Option<HashMap<String, Obj>> = None;
    let mut annots_out = Vec::new();
    // Rewritten annotations become new objects (annotations must be indirect).
    let mut extra: Vec<(u32, Obj)> = Vec::new();
    if let Some(a) = page.get(b"Annots").cloned() {
        if let Obj::Array(items) = doc.resolve(&a)? {
            for item in items {
                let annot = doc.resolve(&item)?;
                let is_link = annot.get(b"Subtype").is_some_and(|s| s.is_name(b"Link"));
                let action = match annot.get(b"A").cloned() {
                    Some(a) => Some(doc.resolve(&a)?),
                    None => None,
                };
                let dest = match (annot.get(b"Dest").cloned(), &action) {
                    (Some(d), _) => Some(d),
                    (None, Some(a)) if a.get(b"S").is_some_and(|s| s.is_name(b"GoTo")) => a.get(b"D").cloned(),
                    _ => None,
                };
                let (Some(dest), true) = (dest, is_link) else {
                    annots_out.push(item);
                    continue;
                };
                let Some(r) = rect(annot.get(b"Rect")) else { continue };
                // Destination: an array [page /XYZ left top zoom], a name or string (looked up
                // here), or a dictionary with /D.
                let mut d = doc.resolve(&dest)?;
                let mut name = None;
                let mut via_name = None;
                if matches!(d, Obj::Str(_) | Obj::Name(_)) {
                    let n = name_text(&d).unwrap_or_default();
                    let table = named.get_or_insert_with(|| doc.named_dests());
                    match table.get(&n).cloned() {
                        Some(v) => {
                            d = doc.resolve(&v)?;
                            via_name = Some(n);
                        }
                        None => {
                            name = Some(n);
                            d = Obj::Null;
                        }
                    }
                }
                if let Some(inner) = d.get(b"D").cloned() {
                    d = doc.resolve(&inner)?;
                } else if let (Some(n), Obj::Array(a)) = (&via_name, &d) {
                    // A name the document hasn't defined by the end of this PDF: pdfTeX and LuaTeX
                    // define it as a bare [page /Fit] on the page they finish on, which is this one.
                    // hyperref's own destinations come as << /D [...] >>.
                    let stand_in =
                        a.len() == 2 && a[1].is_name(b"Fit") && matches!(a[0], Obj::Ref(p, _) if p == pages[i].0);
                    if stand_in {
                        name = Some(n.clone());
                    }
                }
                let target = match (&d, name) {
                    (_, Some(n)) => match known.get(&n) {
                        Some(&(page, x, y)) => Some(Target::Page { page, x, y }),
                        None => Some(Target::Name(n)),
                    },
                    (Obj::Array(a), None) => {
                        explicit_dest(a, &page_index).map(|(page, x, y)| Target::Page { page, x, y })
                    }
                    _ => None,
                };
                // Keep the annotation's look (border, highlight); the action becomes a page number.
                let mut rewritten = dict_without(&annot, &[b"A", b"Dest", b"P"]);
                if let (Some(Target::Page { page, x, y }), Obj::Dict(e)) = (&target, &mut rewritten) {
                    let num = |v: Option<f64>| {
                        v.map_or(Obj::Word(b"null".to_vec()), |v| {
                            Obj::Num(format!("{v}").into_bytes(), v)
                        })
                    };
                    let p = f64::from(page - 1);
                    e.push((
                        b"/Dest".to_vec(),
                        Obj::Array(vec![
                            Obj::Num(format!("{}", page - 1).into_bytes(), p),
                            Obj::Name(b"/XYZ".to_vec()),
                            num(*x),
                            num(*y),
                            Obj::Word(b"null".to_vec()),
                        ]),
                    ));
                }
                if let Some(target) = target {
                    links.push(Link { rect: r, target });
                }
                let id = u32::MAX - 16 - extra.len() as u32;
                extra.push((id, rewritten));
                annots_out.push(Obj::Ref(id, 0));
            }
        }
    }

    // The new page dictionary: inherited attributes made explicit, parent replaced below.
    let pages_num = u32::MAX - 1;
    let mut new_page: Vec<(Vec<u8>, Obj)> = entries
        .iter()
        .filter(|(k, _)| !matches!(&k[1..], b"Parent" | b"Annots" | b"B" | b"Thumb"))
        .cloned()
        .collect();
    for (k, v) in inherited {
        if !new_page.iter().any(|(kk, _)| *kk == k) {
            new_page.push((k, v));
        }
    }
    if !annots_out.is_empty() {
        new_page.push((b"/Annots".to_vec(), Obj::Array(annots_out)));
    }
    new_page.push((b"/Parent".to_vec(), Obj::Ref(pages_num, 0)));
    let new_page = Obj::Dict(new_page);

    // Everything the page reaches, except other pages and the page tree.
    let cat = doc.catalog()?;
    let oc = cat.get(b"OCProperties").cloned();
    let mut order = vec![page_num];
    let mut objects: HashMap<u32, Indirect> = HashMap::new();
    objects.insert(
        page_num,
        Indirect {
            value: new_page,
            stream: None,
        },
    );
    let mut todo = Vec::new();
    refs(&objects[&page_num].value, &mut todo);
    for (id, o) in extra {
        refs(&o, &mut todo);
        objects.insert(id, Indirect { value: o, stream: None });
        order.push(id);
    }
    if let Some(o) = &oc {
        refs(o, &mut todo);
    }
    while let Some(n) = todo.pop() {
        if objects.contains_key(&n) || n == pages_num {
            continue;
        }
        if !doc.xref.contains_key(&n) {
            if let Some(text) = supplement.get(&n) {
                if let Ok(value @ Obj::Dict(_)) = (Lexer { b: text, pos: 0 }).object(0) {
                    refs(&value, &mut todo);
                    objects.insert(n, Indirect { value, stream: None });
                    order.push(n);
                }
            }
            continue;
        }
        let o = doc.fetch(n)?;
        let t = o.value.get(b"Type");
        if page_index.contains_key(&n)
            || t.is_some_and(|t| t.is_name(b"Pages") || t.is_name(b"Page") || t.is_name(b"Catalog"))
        {
            continue; // cut: written as null
        }
        let value = if o.stream.is_some() {
            dict_without(&o.value, &[b"Length"])
        } else {
            o.value.clone()
        };
        refs(&value, &mut todo);
        objects.insert(
            n,
            Indirect {
                value,
                stream: o.stream,
            },
        );
        order.push(n);
        if order.len() > 200_000 {
            return Err("page reaches too many objects".into());
        }
    }

    // Renumber densely: page 1, then the others, then the page tree and the catalog.
    let mut map: HashMap<u32, u32> = HashMap::new();
    for (k, n) in order.iter().enumerate() {
        map.insert(*n, k as u32 + 1);
    }
    let tree = order.len() as u32 + 1;
    let catalog = tree + 1;
    map.insert(pages_num, tree);
    let mut out: Vec<u8> = Vec::with_capacity(pdf.len() / 2);
    out.extend_from_slice(b"%PDF-");
    out.extend_from_slice(if doc.version.is_empty() { b"1.7" } else { &doc.version });
    out.extend_from_slice(b"\n%\xE2\xE3\xCF\xD3\n");
    let mut offsets = Vec::with_capacity(order.len() + 2);
    for n in &order {
        let o = &objects[n];
        offsets.push(out.len());
        out.extend_from_slice(format!("{} 0 obj\n", map[n]).as_bytes());
        match o.stream {
            None => write_obj(&mut out, &o.value, &map),
            Some((a, b)) => {
                let mut d = match &o.value {
                    Obj::Dict(e) => e.clone(),
                    _ => vec![],
                };
                d.push((
                    b"/Length".to_vec(),
                    Obj::Num((b - a).to_string().into_bytes(), (b - a) as f64),
                ));
                write_obj(&mut out, &Obj::Dict(d), &map);
                out.extend_from_slice(b"\nstream\n");
                out.extend_from_slice(&pdf[a..b]);
                out.extend_from_slice(b"\nendstream");
            }
        }
        out.extend_from_slice(b"\nendobj\n");
    }
    offsets.push(out.len());
    out.extend_from_slice(format!("{tree} 0 obj\n<</Type /Pages /Kids [1 0 R] /Count 1>>\nendobj\n").as_bytes());
    offsets.push(out.len());
    let mut cat_out = format!("{catalog} 0 obj\n<</Type /Catalog /Pages {tree} 0 R").into_bytes();
    if let Some(o) = &oc {
        cat_out.extend_from_slice(b" /OCProperties ");
        write_obj(&mut cat_out, o, &map);
    }
    cat_out.extend_from_slice(b">>\nendobj\n");
    out.extend_from_slice(&cat_out);
    let xref = out.len();
    out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", catalog + 1).as_bytes());
    for off in offsets {
        out.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "trailer\n<</Size {} /Root {catalog} 0 R>>\nstartxref\n{xref}\n%%EOF\n",
            catalog + 1
        )
        .as_bytes(),
    );
    Ok(Page {
        pdf: out,
        links,
        source_pages: pages.len(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn extract_page(pdf: &[u8], index: Option<usize>) -> Result<Page, String> {
        extract(pdf, index, &Dests::new(), &HashMap::new())
    }

    /// A small PDF with a classic xref: two pages, a font, a URI link and an internal link
    /// to a named destination on page 1.
    fn sample() -> Vec<u8> {
        let objs: Vec<String> = vec![
            "<</Type /Catalog /Pages 2 0 R /Names <</Dests 9 0 R>>>>".into(),
            "<</Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 200 100]>>".into(),
            "<</Type /Page /Parent 2 0 R /Resources <</Font <</F1 5 0 R>>>> /Contents 6 0 R>>".into(),
            "<</Type /Page /Parent 2 0 R /Resources <</Font <</F1 5 0 R>>>> /Contents 7 0 R /Annots [8 0 R 10 0 R 11 0 R]>>".into(),
            "<</Type /Font /Subtype /Type1 /BaseFont /Helvetica>>".into(),
            "<</Length 33>>\nstream\nBT /F1 12 Tf 10 50 Td (one) Tj ET\nendstream".into(),
            "<</Length 12 0 R>>\nstream\nBT /F1 12 Tf 10 50 Td (two \\(2\\)) Tj ET\nendstream".into(),
            "<</Type /Annot /Subtype /Link /Rect [10 10 50 30] /A <</S /URI /URI (https://example.org)>>>>".into(),
            "<</Names [(intro) [3 0 R /XYZ 0 90 null]]>>".into(),
            "<</Type /Annot /Subtype /Link /Rect [60 10 90 30] /Border [0 0 1] /A <</S /GoTo /D (intro)>> /P 4 0 R>>".into(),
            "<</Type /Annot /Subtype /Link /Rect [100 10 120 30] /Dest (later)>>".into(),
            "39".into(),
        ];
        let mut out = b"%PDF-1.5\n".to_vec();
        let mut offs = vec![];
        for (i, o) in objs.iter().enumerate() {
            offs.push(out.len());
            out.extend_from_slice(format!("{} 0 obj\n{o}\nendobj\n", i + 1).as_bytes());
        }
        let x = out.len();
        out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", objs.len() + 1).as_bytes());
        for o in offs {
            out.extend_from_slice(format!("{o:010} 00000 n \n").as_bytes());
        }
        out.extend_from_slice(
            format!(
                "trailer\n<</Size {} /Root 1 0 R>>\nstartxref\n{x}\n%%EOF\n",
                objs.len() + 1
            )
            .as_bytes(),
        );
        out
    }

    #[test]
    fn last_page_with_links() {
        let pdf = sample();
        let p = extract_page(&pdf, None).unwrap();
        let s = String::from_utf8_lossy(&p.pdf).to_string();
        // the page, its font, its content, the URI link, the two stripped links, tree, catalog
        assert!(s.contains("(two \\(2\\))"), "{s}");
        assert!(s.contains("/MediaBox [0 0 200 100]"), "inherited media box: {s}");
        assert!(s.contains("https://example.org"));
        assert!(!s.contains("GoTo"));
        assert!(!s.contains("(one)"), "page 1 must not be copied: {s}");
        assert!(s.contains("/Border [0 0 1]"));
        assert_eq!(p.links.len(), 2);
        assert_eq!(
            p.links[0].target,
            Target::Page {
                page: 1,
                x: Some(0.0),
                y: Some(90.0)
            }
        );
        assert_eq!(p.links[0].rect, [60.0, 10.0, 90.0, 30.0]);
        assert_eq!(p.links[1].target, Target::Name("later".into()));
        // The internal link now leads to a page number (0-based) the viewer resolves.
        assert!(s.contains("/Dest [0 /XYZ 0 90 null]"), "{s}");
        // A name the last complete PDF knows is resolved.
        let known: Dests = [("later".to_string(), (7, None, Some(500.0)))].into_iter().collect();
        let q = extract(&pdf, None, &known, &HashMap::new()).unwrap();
        assert_eq!(
            q.links[1].target,
            Target::Page {
                page: 7,
                x: None,
                y: Some(500.0)
            }
        );
        assert!(String::from_utf8_lossy(&q.pdf).contains("/Dest [6 /XYZ null 500 null]"));
        // The complete PDF's own table.
        let d = destinations(&pdf).unwrap();
        assert_eq!(d.get("intro"), Some(&(1, Some(0.0), Some(90.0))));
        // The result parses again, has one page, and its stream lengths are right.
        let mut d = Doc::open(&p.pdf).unwrap();
        assert_eq!(d.pages().unwrap().len(), 1);
        let again = extract_page(&p.pdf, Some(0)).unwrap();
        assert!(String::from_utf8_lossy(&again.pdf).contains("(two \\(2\\))"));
    }

    #[test]
    fn first_page_and_strings() {
        let pdf = sample();
        let p = extract_page(&pdf, Some(0)).unwrap();
        assert!(String::from_utf8_lossy(&p.pdf).contains("(one)"));
        assert_eq!(string_bytes(b"(a\\(b\\)\\101\\n)"), b"a(b)A\n".to_vec());
        assert_eq!(string_bytes(b"<48 65 6c6c 6f>"), b"Hello".to_vec());
        assert!(extract_page(b"%PDF-1.5\nxyz", None).is_err());
    }
}
