//! New citations in the live preview without waiting for the next latexmk build.
//!
//! When a complete live run cites keys the bibliography it read doesn't have, BibTeX is run on
//! a small .bib holding only the cited entries (plus the entries they cross-reference and every
//! @string and @preamble), with the document's own style. On a cryptobib paper that takes a few
//! tens of milliseconds instead of ~2 s for BibTeX reading all of crypto.bib, and gives the same
//! .bbl. biblatex (biber) documents are left to the normal build.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// What a document's .aux files ask BibTeX for.
#[derive(Debug, Default, PartialEq)]
pub struct Request {
    /// Cited keys in citation order, without duplicates (`*` for \nocite{*}).
    pub keys: Vec<String>,
    pub style: Option<String>,
    pub databases: Vec<String>,
}

/// Arguments of every `\name{...}` in `text`.
fn args<'a>(text: &'a str, name: &str) -> Vec<&'a str> {
    let pat = format!("\\{name}{{");
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(i) = rest.find(&pat) {
        let after = &rest[i + pat.len()..];
        match after.find('}') {
            Some(j) => {
                out.push(&after[..j]);
                rest = &after[j + 1..];
            }
            None => break,
        }
    }
    out
}

/// Reads the main .aux (and the .aux files it \@input's, through `read`) in order.
pub fn request(main_aux: &str, read: &dyn Fn(&str) -> Option<String>) -> Request {
    let mut req = Request::default();
    let mut seen = HashSet::new();
    let mut visited = HashSet::new();
    walk(main_aux, read, &mut req, &mut seen, &mut visited, 0);
    req
}

fn walk(
    text: &str,
    read: &dyn Fn(&str) -> Option<String>,
    req: &mut Request,
    seen: &mut HashSet<String>,
    visited: &mut HashSet<String>,
    depth: usize,
) {
    for line in text.lines() {
        let line = line.trim_start();
        if let Some(rest) = line.strip_prefix("\\citation{") {
            if let Some(list) = rest.split('}').next() {
                for k in list.split(',').map(str::trim).filter(|k| !k.is_empty()) {
                    if seen.insert(k.to_lowercase()) {
                        req.keys.push(k.to_string());
                    }
                }
            }
        } else if line.starts_with("\\bibstyle{") {
            req.style = args(line, "bibstyle").first().map(|s| s.trim().to_string());
        } else if line.starts_with("\\bibdata{") {
            if let Some(list) = args(line, "bibdata").first() {
                req.databases = list
                    .split(',')
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect();
            }
        } else if line.starts_with("\\@input{") && depth < 8 {
            for name in args(line, "@input") {
                if visited.insert(name.to_string()) {
                    if let Some(t) = read(name) {
                        walk(&t, read, req, seen, visited, depth + 1);
                    }
                }
            }
        }
    }
}

/// Keys the .bbl already defines (`\bibitem{key}` or `\bibitem[label]{key}`).
pub fn bbl_keys(bbl: &str) -> HashSet<String> {
    let mut out = HashSet::new();
    for line in bbl.lines() {
        let Some(mut rest) = line.trim_start().strip_prefix("\\bibitem") else {
            continue;
        };
        if rest.starts_with('[') {
            // Skip a bracketed label, which may hold braces.
            let mut depth = 0i32;
            let mut end = None;
            for (i, c) in rest.char_indices() {
                match c {
                    '{' => depth += 1,
                    '}' => depth -= 1,
                    ']' if depth == 0 => {
                        end = Some(i);
                        break;
                    }
                    _ => {}
                }
            }
            match end {
                Some(i) => rest = &rest[i + 1..],
                None => continue,
            }
        }
        if let Some(r) = rest.strip_prefix('{') {
            if let Some(j) = r.find('}') {
                out.insert(r[..j].trim().to_lowercase());
            }
        }
    }
    out
}

/// One entry of a .bib file: its type, key and bytes.
struct Entry<'a> {
    kind: String,
    key: String,
    text: &'a [u8],
}

/// Splits a .bib file into entries. Text outside entries is ignored, as BibTeX does.
fn entries(b: &[u8]) -> Vec<Entry<'_>> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(off) = b[i..].iter().position(|&c| c == b'@') {
        let start = i + off;
        let mut j = start + 1;
        while j < b.len() && (b[j].is_ascii_alphanumeric() || b[j] == b'_') {
            j += 1;
        }
        let kind = String::from_utf8_lossy(&b[start + 1..j]).to_lowercase();
        while j < b.len() && b[j].is_ascii_whitespace() {
            j += 1;
        }
        if j >= b.len() || (b[j] != b'{' && b[j] != b'(') || kind.is_empty() {
            i = start + 1;
            continue;
        }
        let (open, close) = if b[j] == b'{' { (b'{', b'}') } else { (b'(', b')') };
        // The entry ends at the delimiter matching the opening one (braces nest inside).
        let mut depth = 0i32;
        let mut k = j;
        let mut end = None;
        while k < b.len() {
            let c = b[k];
            if c == b'{' || (open == b'(' && c == open && depth == 0) {
                depth += 1;
            } else if c == b'}' || (close == b')' && c == close && depth == 1) {
                depth -= 1;
                if depth == 0 {
                    end = Some(k + 1);
                    break;
                }
            }
            k += 1;
        }
        let Some(end) = end else { break };
        let key = if kind == "string" || kind == "preamble" || kind == "comment" {
            String::new()
        } else {
            let body = &b[j + 1..end];
            let stop = body
                .iter()
                .position(|&c| c == b',' || c == b'}' || c == b')')
                .unwrap_or(body.len());
            String::from_utf8_lossy(&body[..stop]).trim().to_lowercase()
        };
        out.push(Entry {
            kind,
            key,
            text: &b[start..end],
        });
        i = end;
    }
    out
}

/// The `crossref` field of an entry, lowercased.
fn crossref(text: &[u8]) -> Option<String> {
    let lower: Vec<u8> = text.iter().map(u8::to_ascii_lowercase).collect();
    let mut from = 0;
    while let Some(p) = find(&lower[from..], b"crossref") {
        let at = from + p;
        from = at + 8;
        // A field name: preceded by a separator.
        if at > 0 && (lower[at - 1].is_ascii_alphanumeric() || lower[at - 1] == b'_') {
            continue;
        }
        let mut k = at + 8;
        while k < lower.len() && lower[k].is_ascii_whitespace() {
            k += 1;
        }
        if k >= lower.len() || lower[k] != b'=' {
            continue;
        }
        k += 1;
        while k < lower.len() && lower[k].is_ascii_whitespace() {
            k += 1;
        }
        if k >= lower.len() || (lower[k] != b'{' && lower[k] != b'"') {
            continue;
        }
        let stop = if lower[k] == b'{' { b'}' } else { b'"' };
        let s = k + 1;
        let e = lower[s..].iter().position(|&c| c == stop)? + s;
        return Some(String::from_utf8_lossy(&lower[s..e]).trim().to_string());
    }
    None
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

/// The .bib for `keys`: every @string and @preamble of `files` (in order), then the cited
/// entries and the entries they cross-reference (those after, as BibTeX requires).
/// None when a key is `*` or none of the keys is found.
pub fn trimmed(files: &[Vec<u8>], keys: &[String]) -> Option<Vec<u8>> {
    if keys.iter().any(|k| k == "*") {
        return None;
    }
    let mut strings: Vec<&[u8]> = Vec::new();
    let mut by_key: HashMap<String, &[u8]> = HashMap::new();
    let parsed: Vec<Vec<Entry>> = files.iter().map(|f| entries(f)).collect();
    for list in &parsed {
        for e in list {
            if e.kind == "string" || e.kind == "preamble" {
                strings.push(e.text);
            } else if !e.key.is_empty() && e.kind != "comment" {
                by_key.entry(e.key.clone()).or_insert(e.text);
            }
        }
    }
    let mut cited: Vec<String> = Vec::new();
    let mut parents: Vec<String> = Vec::new();
    let mut have: HashSet<String> = HashSet::new();
    for k in keys {
        let k = k.to_lowercase();
        if by_key.contains_key(&k) && have.insert(k.clone()) {
            cited.push(k);
        }
    }
    if cited.is_empty() {
        return None;
    }
    let mut todo = cited.clone();
    while let Some(k) = todo.pop() {
        if let Some(p) = by_key.get(&k).and_then(|t| crossref(t)) {
            if by_key.contains_key(&p) && have.insert(p.clone()) {
                parents.push(p.clone());
                todo.push(p);
            }
        }
    }
    // A cited entry that is also some other entry's parent must come after its children.
    let parent_set: HashSet<&String> = parents.iter().collect();
    let mut out = Vec::new();
    for s in strings {
        out.extend_from_slice(s);
        out.extend_from_slice(b"\n\n");
    }
    for k in cited.iter().filter(|k| !parent_set.contains(k)).chain(parents.iter()) {
        out.extend_from_slice(by_key[k]);
        out.extend_from_slice(b"\n\n");
    }
    Some(out)
}

/// Where BibTeX would find database `name`: next to the main file, else through kpathsea.
pub fn locate(name: &str, docdir: &Path) -> Option<PathBuf> {
    let file = if name.ends_with(".bib") {
        name.to_string()
    } else {
        format!("{name}.bib")
    };
    let local = docdir.join(&file);
    if local.is_file() {
        return Some(local);
    }
    let out = Command::new("kpsewhich")
        .arg(&file)
        .current_dir(docdir)
        .env("PATH", crate::engine::TOOLCHAIN_PATH)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let p = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!p.is_empty()).then(|| PathBuf::from(p))
}

/// Runs BibTeX for `req` in `work` (created, emptied) and returns the .bbl it wrote.
pub fn run(req: &Request, docdir: &Path, work: &Path, bibtex: &Path) -> Result<PathBuf, String> {
    let style = req.style.as_deref().ok_or("no \\bibstyle")?;
    if req.databases.is_empty() {
        return Err("no \\bibdata".into());
    }
    let mut files = Vec::new();
    for d in &req.databases {
        let p = locate(d, docdir).ok_or_else(|| format!("{d}.bib not found"))?;
        files.push(fs::read(&p).map_err(|e| format!("{}: {e}", p.display()))?);
    }
    let bib = trimmed(&files, &req.keys).ok_or("no cited entry found")?;
    let _ = fs::remove_dir_all(work);
    fs::create_dir_all(work).map_err(|e| e.to_string())?;
    let mut aux = String::from("\\relax\n");
    for k in &req.keys {
        aux.push_str(&format!("\\citation{{{k}}}\n"));
    }
    aux.push_str(&format!("\\bibstyle{{{style}}}\n\\bibdata{{leaf-cited}}\n"));
    fs::write(work.join("leaf.aux"), aux).map_err(|e| e.to_string())?;
    fs::write(work.join("leaf-cited.bib"), bib).map_err(|e| e.to_string())?;
    // The document's own .bst first (a trailing ':' keeps TeX Live's own search path).
    let mut child = Command::new(bibtex)
        .arg("leaf")
        .current_dir(work)
        .env("PATH", crate::engine::TOOLCHAIN_PATH)
        .env("BSTINPUTS", format!("{}:", docdir.display()))
        .env("BIBINPUTS", format!("{}:", work.display()))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("cannot start bibtex: {e}"))?;
    let t = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break, // BibTeX exits 1 on warnings (e.g. a missing field): the .bbl is still good.
            Ok(None) if t.elapsed() < Duration::from_secs(10) => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("bibtex took too long".into());
            }
        }
    }
    let bbl = work.join("leaf.bbl");
    if fs::metadata(&bbl).map(|m| m.len() > 0).unwrap_or(false) {
        Ok(bbl)
    } else {
        Err("bibtex wrote no .bbl".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_citations_in_order_through_included_aux() {
        let main = "\\relax\n\\citation{B,a}\n\\@input{chap.aux}\n\\citation{b}\n\\bibstyle{plain}\n\\bibdata{x,y}\n";
        let read = |n: &str| (n == "chap.aux").then(|| "\\citation{C}\n".to_string());
        let r = request(main, &read);
        assert_eq!(r.keys, vec!["B", "a", "C"]);
        assert_eq!(r.style.as_deref(), Some("plain"));
        assert_eq!(r.databases, vec!["x", "y"]);
    }

    #[test]
    fn bbl_keys_skip_labels_with_braces() {
        let bbl = "\\bibitem{One}\n\\bibitem[{Two et~al.}(2020)]{two}\n";
        let k = bbl_keys(bbl);
        assert!(k.contains("one") && k.contains("two") && k.len() == 2);
    }

    #[test]
    fn trimmed_keeps_strings_cited_and_crossrefs_after_children() {
        let a = b"@string{ac = \"Advances\"}\n@InProceedings{c1, title={A {nested} t}, crossref = {P}}\n@inproceedings{other, title={x}}\n@proceedings{p, booktitle=ac}\n".to_vec();
        let out = String::from_utf8(trimmed(&[a], &["C1".to_string()]).unwrap()).unwrap();
        let (s, c, p) = (
            out.find("@string").unwrap(),
            out.find("@InProceedings{c1").unwrap(),
            out.find("@proceedings{p").unwrap(),
        );
        assert!(s < c && c < p, "{out}");
        assert!(!out.contains("other"));
        assert!(trimmed(&[b"@misc{z,}".to_vec()], &["*".to_string()]).is_none());
    }
}
