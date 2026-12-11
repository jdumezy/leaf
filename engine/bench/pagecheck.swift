// PDFKit side of the page check (see pagecheck.py): every one-page PDF must open in PDFKit with
// the same text as the page it was cut from, keep its URI links, and, once put into the complete
// PDF the way Leaf does it (LivePageLinks.apply), have every internal link point at the page the
// complete PDF's links point at. (In the PDF of pages 1..n, a link to a destination defined later
// points at page n itself: pdfTeX/LuaTeX's stand-in. The engine sends those by name.)
//   mkdir -p /tmp/pc && cp pagecheck.swift /tmp/pc/main.swift   (top-level code must be in main.swift)
//   swiftc -O -o pagecheck ../../Sources/Leaf/Build/LivePageLinks.swift /tmp/pc/main.swift
//   ./pagecheck DIR
import Foundation
import PDFKit

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let manifest = try! JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("manifest.json"))) as! [String: Any]
let label = manifest["label"] as? String ?? ""
guard let donePath = manifest["done"] as? String else { print("no complete PDF"); exit(1) }
let doneURL = URL(fileURLWithPath: donePath)
let names = LivePageLinks.namedDestinations(of: doneURL)

func close(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 0.6 && abs(a.minY - b.minY) < 0.6 && abs(a.maxX - b.maxX) < 0.6 && abs(a.maxY - b.maxY) < 0.6
}

func goTo(_ a: PDFAnnotation) -> PDFDestination? {
    a.destination ?? (a.action as? PDFActionGoTo)?.destination
}

var good = 0, total = 0, internalLinks = 0, internalOK = 0, forward = 0, forwardResolved = 0
let entries = (manifest["pages"] as? [[String: Any]] ?? []).sorted { ($0["page"] as! Int) < ($1["page"] as! Int) }
for e in entries {
    total += 1
    let n = e["page"] as! Int
    guard let fullPath = e["full"] as? String, let full = PDFDocument(url: URL(fileURLWithPath: fullPath)),
          let fp = full.page(at: n - 1) else { print("page \(n): no full PDF"); continue }
    guard let single = PDFDocument(url: URL(fileURLWithPath: e["pdf"] as! String)), single.pageCount == 1,
          let sp = single.page(at: 0) else { print("page \(n): PDFKit can't open the one-page PDF"); continue }
    let textSame = fp.string == sp.string
    let urls = { (p: PDFPage) in p.annotations.compactMap { ($0.url ?? ($0.action as? PDFActionURL)?.url)?.absoluteString }.sorted() }
    let urlsSame = urls(fp) == urls(sp)
    let links = (e["links"] as? [[String: Any]] ?? []).compactMap(LiveLink.init(json:))
    // Put the page into the complete PDF as Leaf does, then follow its links.
    guard let base = PDFDocument(url: doneURL), n <= base.pageCount else { print("page \(n): no base"); continue }
    base.insert(sp, at: n - 1)
    base.removePage(at: n)
    LivePageLinks.apply(links, to: sp, in: base, names: { names })
    var pageOK = true
    let truthDoc = PDFDocument(url: doneURL)!
    let truth = truthDoc.page(at: n - 1)!
    for a in truth.annotations where a.type == "Link" && a.url == nil && !(a.action is PDFActionURL) {
        if let action = a.action, !(action is PDFActionGoTo) { continue } // named and remote actions stay as they are
        if let target = goTo(a)?.page, truthDoc.index(for: target) != NSNotFound {
            internalLinks += 1
            let want = truthDoc.index(for: target)
            let hit = sp.annotations.first { close($0.bounds, a.bounds) && goTo($0)?.page.map { base.index(for: $0) } == want }
            if hit != nil { internalOK += 1 } else { pageOK = false; print("page \(n): link at \(a.bounds) to page \(want + 1) lost") }
        } else {
            forward += 1
            if sp.annotations.contains(where: { close($0.bounds, a.bounds) && goTo($0)?.page != nil }) { forwardResolved += 1 }
        }
    }
    if textSame && urlsSame && pageOK { good += 1 } else {
        print("page \(n): text \(textSame ? "same" : "differs"), URIs \(urlsSame ? "same" : "differ")")
    }
}
print("\(label) PDFKit: \(good)/\(total) pages with identical text, URIs and internal links; " +
      "internal links \(internalOK)/\(internalLinks) to the same page; " +
      "internal links without a page in the complete PDF: \(forward) (\(forwardResolved) given one)")
