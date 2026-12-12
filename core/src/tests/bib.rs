//! The BibTeX index through its C interface.

use super::*;

#[test]
fn bib_parse_concat_crossref_source_and_lifecycle() {
    let bib = LeafBibIndex::new();
    let child = r#"@InProceedings(Keith05,
  title = "{On} {\"o}" # { and {Nested} {\'e}},
  author = "Ada Garc{\'i}a and Frédéric Brontë",
  crossref = parent,
)"#;
    let bytes = format!(
        "% @book{{ignored}}\r\n@Preamble{{\"@article{{bogus}}\"}}\r\n@comment(ignored {{@misc{{nothing}}}})\r\n{child}\r\n@comment\n@book{{bad, title = {{unclosed\n@book{{survivor, year=2024}}\n"
    );
    bib.set_file("child.bib".into(), bytes.as_bytes());
    bib.set_file(
        "parents.bib".into(),
        br#"@Proceedings{Parent, title=conf # " Proceedings", crossref={Grand}}
@book{Grand, year = 2005, author= "Inherited Author"}"#,
    );
    bib.set_file(
        "strings.bib".into(),
        br#"@string(CONF = pre # " '05")
@String{pre = "Crypto"}"#,
    );
    assert_eq!(bib.count(), 4);
    assert_eq!(bib.entry_source("keith05").as_deref(), Some(child));
    assert_eq!(bib.entry_source("Missing"), None);
    let json = bib.search("garcía crypto 2005", 20);
    assert!(json.starts_with(r#"[{"key":"Keith05","title":"On o and Nested e","authors":"Ada Garcia and Frederic Bronte","venue":"Crypto '05 Proceedings","year":"2005","type":"inproceedings","file":"child.bib","line":3,"score":"#), "{json}");
    assert_eq!(bib.search("something unknown", 20), "[]");
    assert_eq!(bib.search("", 0), "[]");
    bib.set_file("strings.bib".into(), br#"@string{conf = {New Venue}}"#);
    assert!(bib.search("Keith05", 1).contains("New Venue Proceedings"));
    bib.remove_file("parents.bib");
    assert_eq!(bib.count(), 2);
    assert!(bib.search("Keith05", 1).contains(r#""year":"""#));
    bib.set_file("child.bib".into(), b"@misc{new}");
    assert_eq!(bib.count(), 1);
    assert_eq!(bib.entry_source("Keith05"), None);
}

#[test]
fn bib_rank_key_words_initials_and_recency() {
    let bib = LeafBibIndex::new();
    bib.set_file("test.bib".into(), br#"
@inproceedings{STOC:Regev05, author = {Oded Regev}, title = {On Lattices and Learning with Errors}, year=2005}
@inproceedings{X2, author = {Oded Regev}, title = {On Lattices}, year=2024}
@inproceedings{C:Gentry09, title={Homomorphic Encryption}, year=2009}
@inproceedings{C:Gentry09x, title={Homomorphic Encryption}, year=2020}
@inproceedings{C:BonehF01, author={Dan Boneh and Matt Franklin}, title={Identity-Based Encryption from the Weil Pairing}, year=2001}
@article{X3, title={A Variant of Boneh-Franklin IBE}, year=2020}
@article{X4, title={Proof of Stake}, year=2020}
@book{X1, title={Lattices}, year=2020}
@book{X0, title={Lattices}, year=2021}
"#);
    for (q, key) in [
        ("c:gentry09", "C:Gentry09"),
        ("C:Gent", "C:Gentry09"),
        ("regev lattices 2005", "STOC:Regev05"),
        ("rege latt", "STOC:Regev05"),
        ("boneh franklin ibe", "C:BonehF01"),
        ("db frank", "C:BonehF01"),
        ("d boneh", "C:BonehF01"),
        ("bf weil", "C:BonehF01"),
        ("pos", "X4"),
    ] {
        let json = bib.search(q, 20);
        assert!(
            json.starts_with(&format!("[{{\"key\":\"{key}\"")),
            "{q}: {json}"
        );
    }
    let json = bib.search("lattices", 20);
    assert!(
        json.find("X0").unwrap() < json.find("X1").unwrap(),
        "{json}"
    );
    assert!(!bib.search("regev 2005", 20).contains("X2"));
}

#[test]
fn bib_recovers_after_corruption_and_folds_latin_accents() {
    let bib = LeafBibIndex::new();
    let mut source = "@book{broken,title={unclosed\n".repeat(1_000);
    source.push_str(
        "@comment\n@article{Good, author={Đỗ, Anh}, title={A well-formed title}, year=2025}\n",
    );
    bib.set_file("broken.bib".into(), source.as_bytes());
    assert_eq!(bib.count(), 1);
    let json = bib.search("do well 2025", 20);
    assert!(json.starts_with(r#"[{"key":"Good""#), "{json}");
    assert!(json.contains(r#""authors":"Do, Anh""#), "{json}");
    assert!(json.contains(r#""line":1001"#), "{json}");

    bib.set_file(
        "unbroken.bib".into(),
        b"@preamble{\"a\" # \"b\"}\n@comment\n@book{Example, title={An @article{quoted} in a literal}}",
    );
    assert_eq!(bib.count(), 2);
    assert!(
        bib.search("example", 1)
            .contains("An @articlequoted in a literal")
    );
}

#[test]
fn bib_duplicates_venues_labels_and_macro_crossref() {
    let bib = LeafBibIndex::new();
    // cryptobib layout: venue macros in abbrev.bib, crossref through a macro.
    bib.set_file(
        "abbrev.bib".into(),
        br#"@string{stocname = "Annual ACM Symposium on Theory of Computing"}
@string{stoc09 = "STOC09"}
@string{stoc09name = "41st " # stocname}"#,
    );
    bib.set_file(
        "crypto.bib".into(),
        br#"@InProceedings{STOC:Gentry09, author = "Craig Gentry", title = "Fully homomorphic encryption using ideal lattices", booktitle = stoc09name, year = 2009}
@InProceedings{CANS:GenHal09, author = "Craig Gentry and Shai Halevi", title = "Another Gentry paper", year = 2011}
@InProceedings{PETS:FHESBD12, author = "David Fifield", title = "Evading censorship", year = 2012}
@InProceedings{C:Other12, author = "Someone Else", title = "Bootstrapping FHE", year = 2012}
@Misc{EPRINT:Gentry09, author = "Craig Gentry", title = "A fully homomorphic encryption scheme", year = 2009, howpublished = "Cryptology ePrint Archive, Report 2009/000"}"#,
    );
    bib.set_file(
        "crypto_crossref.bib".into(),
        br#"@InProceedings{STOC:Gentry09, author = "Craig Gentry", title = "Fully homomorphic encryption using ideal lattices", crossref = stoc09}
@Proceedings{STOC09, title = stoc09name, booktitle = stoc09name, year = 2009}"#,
    );
    assert_eq!(bib.count(), 7);
    let json = bib.search("STOC:Gentry09", 20);
    // One hit per key, from the last file defining it, with inherited fields.
    assert_eq!(
        json.matches(r#""key":"STOC:Gentry09""#).count(),
        1,
        "{json}"
    );
    assert!(json.contains(r#""venue":"41st Annual ACM Symposium on Theory of Computing","year":"2009","type":"inproceedings","file":"crypto_crossref.bib""#), "{json}");
    assert!(
        bib.search("2009/000", 5)
            .contains(r#""venue":"Cryptology ePrint Archive, Report 2009/000""#)
    );
    // Typed key words split at digits: "gentry 09".
    let json = bib.search("gentry 09", 20);
    assert!(
        json.starts_with(r#"[{"key":"STOC:Gentry09""#)
            || json.starts_with(r#"[{"key":"EPRINT:Gentry09""#),
        "{json}"
    );
    // The key label names the authors: Gentry's own papers first...
    let json = bib.search("gentry", 20);
    assert!(
        json.find("CANS:GenHal09").unwrap() > json.find("STOC:Gentry09").unwrap(),
        "{json}"
    );
    // ...but only as a whole name: "fhe" is not "FHESBD".
    let json = bib.search("fhe", 20);
    assert!(json.starts_with(r#"[{"key":"C:Other12""#), "{json}");
    // Proceedings are searchable too, and limits are honored.
    assert_eq!(
        bib.search("theory computing", 2).matches("\"key\"").count(),
        2
    );
    assert_eq!(bib.search("", 3).matches("\"key\"").count(), 3);
    assert_eq!(bib.search("zzzz", 3), "[]");
    assert_eq!(bib.search(":", 3), "[]");
}

#[test]
fn bib_clean_keeps_command_arguments_searchable() {
    let bib = LeafBibIndex::new();
    bib.set_file(
        "tex.bib".into(),
        br#"@misc{K, title = {On $S|\text{LWE}\rangle$ against $\mathsf {AC}^0$}, author = {Delia Grigori\textcommabelow{t}a and Tommaso d'\relax Orsi}, howpublished = {\url{https://example.org}}}"#,
    );
    let json = bib.search("lwe ac grigorita orsi", 5);
    assert!(
        json.contains(r#""title":"On $S|LWE\\rangle$ against $AC^0$""#),
        "{json}"
    );
    assert!(
        json.contains(r#""authors":"Delia Grigorita and Tommaso d'Orsi""#),
        "{json}"
    );
    assert!(json.contains(r#""venue":"https://example.org""#), "{json}");
}

#[test]
fn bib_background_build_is_coherent() {
    let bib = std::sync::Arc::new(LeafBibIndex::new());
    assert_eq!(bib.search("anything", 5), "[]");
    let writer = {
        let bib = bib.clone();
        std::thread::spawn(move || {
            for i in 0..50 {
                let source = format!("@article{{Key{i}, title={{Title number {i}}}, year=2000}}");
                bib.set_file(format!("file{}.bib", i % 7), source.as_bytes());
            }
        })
    };
    for _ in 0..200 {
        let json = bib.search("title number", 100);
        assert!(json.starts_with('[') && json.ends_with(']'));
    }
    writer.join().unwrap();
    // A search right after set_file sees the new file.
    bib.set_file("file0.bib".into(), b"@article{Fresh, title={Fresh}}");
    assert!(bib.search("fresh", 5).starts_with(r#"[{"key":"Fresh""#));
    assert_eq!(
        bib.search("title number", 100).matches("\"key\"").count(),
        6
    );
    // Dropping the index while a build runs is fine.
    let big: String = (0..20_000)
        .map(|i| format!("@article{{K{i}, title={{T {i}}}}}\n"))
        .collect();
    let index = LeafBibIndex::new();
    index.set_file("big.bib".into(), big.as_bytes());
    drop(index);
    let index = LeafBibIndex::new();
    index.set_file("big.bib".into(), big.as_bytes());
    assert_eq!(index.wait_ready(), 20_000);
}

#[test]
fn shared_large_bibliographies_keep_project_paths_macros_and_edits() {
    let a = LeafBibIndex::new();
    let b = LeafBibIndex::new();
    let mut bytes = vec![b' '; 1024 * 1024];
    bytes.extend_from_slice(b"@misc{A, title=conf}");
    a.set_file("a/crypto.bib".into(), &bytes);
    b.set_file("b/crypto.bib".into(), &bytes);
    a.set_file("a/macros.bib".into(), br#"@string{conf="First"}"#);
    b.set_file("b/macros.bib".into(), br#"@string{conf="Second"}"#);
    let first = a.search("A", 1);
    let second = b.search("A", 1);
    assert!(first.contains("a/crypto.bib") && first.contains("First"));
    assert!(second.contains("b/crypto.bib") && second.contains("Second"));

    // Same path and length, different contents. The other project keeps the original.
    let key = bytes.iter().position(|&b| b == b'A').unwrap();
    bytes[key] = b'B';
    a.set_file("a/crypto.bib".into(), &bytes);
    assert!(a.entry_source("A").is_none());
    assert!(a.entry_source("B").is_some());
    assert!(b.entry_source("A").is_some());
}
