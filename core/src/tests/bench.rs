//! Timings, ignored by default: `cargo test --release -- --ignored --nocapture --test-threads 1`.

use super::*;

fn percentile(samples: &mut [Duration], p: f64) -> f64 {
    samples.sort_unstable();
    let i = ((samples.len() as f64 - 1.0) * p).round() as usize;
    samples[i].as_secs_f64() * 1000.0
}

/// A directory of LaTeX projects to time the tokenizer on, from LEAF_TESTDATA.
fn testdata() -> Option<std::path::PathBuf> {
    let root = std::path::PathBuf::from(std::env::var_os("LEAF_TESTDATA")?);
    root.is_dir().then_some(root)
}

fn rss_mib() -> f64 {
    let pid = std::process::id().to_string();
    std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &pid])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.trim().parse::<f64>().ok())
        .map_or(0.0, |kib| kib / 1024.0)
}

#[test]
#[ignore = "needs a CryptoBib checkout (LEAF_CRYPTOBIB) and prints timings"]
fn bench_cryptobib() {
    let Some(crypto) = std::env::var_os("LEAF_CRYPTOBIB").map(std::path::PathBuf::from) else {
        println!("LEAF_CRYPTOBIB not set, skipping");
        return;
    };
    // The app indexes every .bib file of the project tree, in tree order.
    let mut files: Vec<_> = (0..4)
        .map(|i| crypto.join(format!("abbrev{i}.bib")))
        .collect();
    files.push(crypto.join("crypto.bib"));
    if std::env::var_os("LEAF_BENCH_CROSSREF").is_some() {
        files.push(crypto.join("crypto_crossref.bib"));
    }
    let data: Vec<_> = files
        .iter()
        .map(|p| (p.display().to_string(), std::fs::read(p).unwrap()))
        .collect();
    let before = rss_mib();
    let index = LeafBibIndex::new();
    let start = Instant::now();
    for (path, contents) in &data {
        index.set_file(path.clone(), contents);
    }
    let indexing = start.elapsed();
    let unique = index.wait_ready();
    let ready = start.elapsed();
    let start = Instant::now();
    black_box(index.search("g", 40));
    let first = start.elapsed();
    let after = rss_mib();
    println!(
        "{} entries ({unique} unique); set_file total {:.1} ms; catalog ready after {:.1} ms; first search {:.2} ms; RSS +{:.0} MiB",
        index.count(),
        indexing.as_secs_f64() * 1000.0,
        ready.as_secs_f64() * 1000.0,
        first.as_secs_f64() * 1000.0,
        after - before
    );
    let queries = [
        "gentry 09",
        "C:Gen",
        "C:Gentry09",
        "lattice",
        "boneh franklin",
        "regev lwe",
        "fhe bootstrapping 2024",
        "ckks",
        "garcía",
        "goldwasser micali",
    ];
    let mut all = Vec::new();
    for query in queries {
        let mut timings = Vec::new();
        for end in query.char_indices().map(|(i, c)| i + c.len_utf8()) {
            let prefix = &query[..end];
            let c_query = CString::new(prefix).unwrap();
            for _ in 0..5 {
                let start = Instant::now();
                let result = unsafe { leaf_bib_search_json(&index, c_query.as_ptr(), 40) };
                timings.push(start.elapsed());
                unsafe { leaf_free_string(result) };
            }
        }
        let json = index.search(query, 40);
        let keys: Vec<_> = json
            .match_indices("{\"key\":\"")
            .take(5)
            .map(|(i, m)| {
                let rest = &json[i + m.len()..];
                &rest[..rest.find('"').unwrap()]
            })
            .collect();
        all.extend_from_slice(&timings);
        println!(
            "  {query:24} typed: p50 {:6.2} ms  max {:6.2} ms  top {keys:?}",
            percentile(&mut timings, 0.5),
            percentile(&mut timings, 1.0),
        );
    }
    println!(
        "  overall p50 {:.2} ms  p99 {:.2} ms",
        percentile(&mut all, 0.5),
        percentile(&mut all, 0.99)
    );
    let start = Instant::now();
    for _ in 0..100 {
        black_box(index.entry_source("STOC:Gentry09"));
    }
    println!(
        "  entry_source {:.3} ms",
        start.elapsed().as_secs_f64() * 10.0
    );
}

fn time_ms(runs: usize, mut f: impl FnMut()) -> (f64, f64) {
    let mut samples: Vec<_> = (0..runs)
        .map(|_| {
            let start = Instant::now();
            f();
            start.elapsed()
        })
        .collect();
    (percentile(&mut samples, 0.5), percentile(&mut samples, 1.0))
}

/// ~300 KB documents: real projects (LEAF_TESTDATA) or a synthetic unit, and
/// pathological shapes.
fn latex_corpora() -> Vec<(&'static str, Vec<u16>)> {
    const SIZE: usize = 300_000;
    let fill = |unit: &str| {
        let mut text = wide(&unit.repeat(SIZE / unit.len().max(1) + 1));
        text.truncate(SIZE);
        text
    };
    let unit = r#"\section{A title with \textbf{markup}}
This paragraph starts with literal text and contains an inline equation $a_{i}+b^2=c$.
% TODO: add a source to the equation below.
\begin{align*}
    \operatorname{rank}(A) &= n \\ % inner comment
    \det(A) &\neq 0
\end{align*}
Plain text with more description of the result, reference \cite{Paper}, and a \verb|literal|.
"#;
    let mut corpora = vec![("synthetic", fill(unit))];
    if let Some(root) = testdata() {
        let mut all = String::new();
        let mut stack = vec![root];
        while let Some(dir) = stack.pop() {
            let mut paths: Vec<_> = std::fs::read_dir(&dir)
                .unwrap()
                .flatten()
                .map(|e| e.path())
                .collect();
            paths.sort();
            for path in paths {
                if path.is_dir() {
                    stack.push(path);
                } else if path
                    .extension()
                    .is_some_and(|e| e == "tex" || e == "sty" || e == "cls")
                {
                    all.push_str(&std::fs::read_to_string(&path).unwrap_or_default());
                }
            }
        }
        corpora.push(("test projects", fill(&all)));
    }
    let line = "word ".repeat(SIZE / 5);
    corpora.push(("one long line", fill(&line)));
    corpora.push(("dollars", fill("$a$ $")));
    corpora.push(("unclosed $ at top", {
        let mut t = wide("$");
        t.extend(fill(unit));
        t.truncate(SIZE);
        t
    }));
    corpora.push((
        "unclosed environments",
        fill("\\begin{equation} x \\end{align} \\begin{"),
    ));
    corpora.push(("huge verbatim", {
        let mut t = wide("\\begin{verbatim}\n");
        t.extend(fill(unit));
        t.truncate(SIZE);
        t
    }));
    corpora.push(("verb without delimiter", fill("\\verb|xx \\verb")));
    corpora.push(("unclosed sections", fill("\\section{")));
    corpora.push(("backslashes", fill("\\\\\\{")));
    corpora.push(("comments", fill("%%%%\n")));
    corpora.push(("frames", fill("\\begin{frame}[")));
    corpora
}

#[test]
#[ignore = "prints LaTeX timings (set LEAF_TESTDATA for real documents)"]
fn bench_tokenizer() {
    for (name, text) in latex_corpora() {
        let mut out = tokens(&text);
        let (tok, tok_max) = time_ms(31, || {
            black_box(unsafe {
                leaf_tokenize(
                    black_box(text.as_ptr()),
                    text.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            });
        });
        let mut offset = 0;
        let (math, math_max) = time_ms(31, || {
            offset = (offset + 9_973) % text.len();
            black_box(latex::math_at(black_box(&text), offset));
        });
        let (scan, scan_max) = time_ms(31, || {
            offset = (offset + 9_973) % text.len();
            black_box(latex::scan_math_at(black_box(&text), offset));
        });
        let (outline, _) = time_ms(5, || {
            black_box(latex::outline(black_box(&text)));
        });
        let (macros, _) = time_ms(5, || {
            black_box(latex::macros(black_box(&text)));
        });
        println!(
            "{name:24} {:7} tokens  tokenize {tok:6.3} (max {tok_max:6.3})  math_at {math:6.3} (max {math_max:6.3}, uncached {scan:6.3} max {scan_max:6.3})  outline {outline:7.3}  macros {macros:7.3} ms",
            out.len()
        );
    }
}
