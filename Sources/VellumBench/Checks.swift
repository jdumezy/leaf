import CoreGraphics
import Foundation
import Vellum

func inspect(_ args: [String]) {
    let t0 = now()
    let doc = open(args[2])
    print("open+fingerprint: \(ms(now() - t0)) for \(doc.pages.count) pages")
    let page = doc.pages[(args.count > 3 ? Int(args[3]) ?? 1 : 1) - 1]
    let t1 = now()
    let text = page.text
    print("text: \(ms(now() - t1)), \(text.glyphs.count) glyphs, \(text.lines.count) lines")
    print(String(text.string.prefix(1500)))
    print("links: \(page.links.count)")
    for l in page.links.prefix(10) { print("  \(l.rect) → \(String(describing: l.target))") }
}

func diff(_ args: [String]) {
    let a = open(args[2]), b = open(args[3])
    print("changed: \(a.changedPages(in: b)) of \(b.pages.count)")
}

func render(_ args: [String]) {
    let doc = open(args[2])
    let out = args[3]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let only = args.count > 4 ? Int(args[4]) : nil
    for (i, p) in doc.pages.enumerated() where only == nil || only == i + 1 {
        let display = DisplayPage(source: p, sourceIndex: i, geometry: p.geometry)
        let size = p.geometry.size
        let w = Int((size.width * 2.6).rounded()), h = Int((size.height * 2.6).rounded())
        for dark in [false, true] {
            if let img = Renderer.render(display, pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage {
                writePNG(img, "\(out)/p\(i + 1)-\(dark ? "dark" : "light").png")
            }
        }
    }
}

/// The reading-mode layout (timed: every page is analysed) and its first pages stacked at fit width.
func reading(_ args: [String]) {
    let doc = open(args[2])
    let pane = CGFloat(args.count > 4 ? Double(args[4]) ?? 600 : 600)
    let t0 = now()
    let display = ReadingLayout.displayPages(doc)
    print("reading layout: \(ms(now() - t0)) for \(doc.pages.count) pages → \(display.count) display pages")
    let fit = ColumnLayout.fitZoom(sizes: display.map(\.geometry.size), width: pane, sample: nil) ?? 1
    var y: CGFloat = 0
    var frames: [CGRect] = []
    for (i, d) in display.enumerated() {
        let size = d.geometry.size
        print("\(i): page \(d.sourceIndex + 1) crop x=\(Int(d.geometry.crop.minX))…\(Int(d.geometry.crop.maxX)) h=\(Int(d.geometry.crop.height)) shown \(Int(size.width * fit))×\(Int(size.height * fit))")
        frames.append(CGRect(x: (pane - size.width * fit) / 2, y: y, width: size.width * fit, height: size.height * fit))
        y += size.height * fit + 8
    }
    let limit = min(frames.count, args.count > 5 ? Int(args[5]) ?? 14 : 14)
    guard limit > 0 else { return }
    let H = Int(frames[limit - 1].maxY), W = Int(pane)
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    for i in 0..<limit {
        let f = frames[i]
        if let img = Renderer.render(display[i], pixelWidth: Int(f.width), pixelHeight: Int(f.height), dark: false, backing: .image)?.cgImage {
            ctx.draw(img, in: CGRect(x: f.minX, y: CGFloat(H) - f.maxY, width: f.width, height: f.height))
        }
    }
    writePNG(ctx.makeImage()!, args[3])
}

/// A display list built from a PDF page against the PDF page: pixel difference and timings.
func displayListFromPDF(_ args: [String]) {
    let doc = open(args[2])
    let n = Int(args[3])!
    let out = args[4]
    if args.count > 5 { DisplayListRenderer.type1Dilation = CGFloat(Double(args[5])!) }
    let page = doc.pages[n - 1]
    let t0 = now()
    guard let built = DisplayListBuilder.build(page, fontDirectory: URL(fileURLWithPath: out).appendingPathComponent("fonts"),
                                               resolve: kpsewhich) else { fatalError("not a PDF page") }
    print("build: \(ms(now() - t0)); \(built.list.lines.count) lines, \(built.list.ops.count) ops, \(built.fonts.fonts.count) fonts, unsupported \(built.unsupported), skipped glyphs \(built.skippedGlyphs)")
    let encoded = built.list.encoded()
    let t1 = now()
    let parsed = try! DisplayList(data: encoded, fonts: built.fonts)
    print("encoded \(encoded.count) bytes; parse \(ms(now() - t1))")
    let listPage = SourcePage(list: parsed, number: n)
    for dark in [false, true] {
        let a = renderImage(page, dark: dark)!
        _ = renderImage(listPage, dark: dark)
        var times: [Double] = []
        var b: CGImage?
        for _ in 0..<10 {
            let t = now()
            b = renderImage(listPage, dark: dark)
            times.append(now() - t)
        }
        writePNG(a, "\(out)/pdf-\(dark ? "dark" : "light").png")
        writePNG(b!, "\(out)/dl-\(dark ? "dark" : "light").png")
        let d = PixelDiff(a, b!)!
        print(String(format: "%@: mean |d| %.3f, signed %.3f, off>40 %.3f%%, render %@", dark ? "dark" : "light",
                     d.mean, d.signed, d.offPercent, stats(times)))
    }
}

/// A display list from the live engine (with its font table) against the PDF page of the same
/// run: parse, render both at 2.6 px/pt in light mode, compare pixels.
func engineDisplayList(_ args: [String]) {
    let fonts = try! FontTable(data: readData(args[3]))
    let t0 = now()
    let list = try! DisplayList(data: readData(args[2]), fonts: fonts)
    let parse = now() - t0
    let page = open(args[4]).pages[Int(args[5])! - 1]
    let listPage = SourcePage(list: list, number: 1)
    let a = renderImage(page)!
    let t1 = now()
    let b = renderImage(listPage)!
    let render = now() - t1
    if args.count > 6 {
        writePNG(a, "\(args[6])/pdf.png")
        writePNG(b, "\(args[6])/dl.png")
    }
    let d = PixelDiff(a, b)!
    print(String(format: "lines %d ops %d fallback %@; parse %.2f ms, render %.2f ms; mean |d| %.3f, off>40 %.3f%%",
                 list.lines.count, list.ops.count, list.fallback ? "yes" : "no", parse * 1000, render * 1000,
                 d.mean, d.offPercent))
}

/// The correctness gate of display lists: every page of a `sprig pagecheck --display-lists`
/// manifest (a display list and a PDF of every page), both rendered at 2.6 px/pt in light mode
/// and compared pixel-wise, and their links compared. One JSON line per page; exits with 1 when
/// a page that would be shown from its display list (no fallback) is above the thresholds.
func gate(_ args: [String]) {
    let manifestURL = URL(fileURLWithPath: args[2])
    var maxMean = 0.5, maxOff = 0.25
    var pngDir: String?
    var k = 3
    while k < args.count {
        switch args[k] {
        case "--mean": maxMean = Double(args[k + 1])!; k += 2
        case "--off": maxOff = Double(args[k + 1])!; k += 2
        case "--png": pngDir = args[k + 1]; k += 2
        default: print("unknown option \(args[k])"); exit(2)
        }
    }
    let manifest = try! JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
    var failed = 0
    for entry in manifest["pages"] as? [[String: Any]] ?? [] {
        let number = entry["page"] as? Int ?? 0
        var out: [String: Any] = ["page": number, "fallback": entry["fallback"] as? String ?? NSNull()]
        defer {
            let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        }
        guard let dlPath = entry["dl"] as? String, let fontsPath = entry["fonts"] as? String,
              let pdfPath = entry["pdf"] as? String,
              let fonts = try? FontTable(data: Data(contentsOf: URL(fileURLWithPath: fontsPath))),
              let dlData = try? Data(contentsOf: URL(fileURLWithPath: dlPath)) else {
            out["status"] = "no display list"
            continue
        }
        out["format"] = String(decoding: dlData.prefix(4), as: UTF8.self)
        let list: DisplayList
        let tParse = now()
        do {
            list = try DisplayList(data: dlData, fonts: fonts)
            out["dl_parse_ms"] = roundedMS(now() - tParse)
        } catch {
            out["status"] = "unreadable: \(error)"
            failed += 1
            continue
        }
        out["vector"] = list.vector
        out["vector_ops"] = list.ops.filter { if case .vector = $0 { return true } else { return false } }.count
        // The reference: the page in the run's complete PDF (resources written at the end of the
        // document, such as PGF's opacity states, are missing from single pages cut mid-run).
        let page: SourcePage
        if let done = manifest["done"] as? String, let full = Optional(open(done)), number >= 1, number <= full.pages.count {
            page = full.pages[number - 1]
            out["reference"] = "done"
        } else {
            let doc = open(pdfPath)
            page = doc.pages[max(0, min(doc.pages.count, entry["pdf_page"] as? Int ?? 1) - 1)]
            out["reference"] = "page"
        }
        let listPage = SourcePage(list: list, number: 1)
        let a = renderImage(page)!
        let t1 = now()
        let b = renderImage(listPage)!
        out["render_ms"] = roundedMS(now() - t1)
        // What the PDF path costs for the same page on screen: open the one-page PDF, render it.
        let t2 = now()
        if let single = open(pdfPath).pages.first {
            _ = renderImage(single)
            out["page_pdf_ms"] = roundedMS(now() - t2)
        }
        guard let d = PixelDiff(a, b) else { out["status"] = "size"; failed += 1; continue }
        out["mean"] = (d.mean * 1000).rounded() / 1000
        out["off_pct"] = (d.offPercent * 1000).rounded() / 1000
        let pixelsOK = d.mean <= maxMean && d.offPercent <= maxOff
        // Links: the display list's rectangles against the PDF's annotations, each edge within
        // 0.6 pt (nested links give the PDF several annotations with one rectangle: compared once).
        func distinct(_ links: [PageLink]) -> [CGRect] {
            var out: [CGRect] = []
            for l in links where !out.contains(where: { $0 == l.rect }) { out.append(l.rect) }
            return out
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 0.6 && abs(a.minY - b.minY) <= 0.6 && abs(a.maxX - b.maxX) <= 0.6 && abs(a.maxY - b.maxY) <= 0.6
        }
        let dlLinks = distinct(listPage.links), pdfLinks = distinct(page.links)
        let unmatched = dlLinks.filter { r in !pdfLinks.contains { near($0, r) } } + pdfLinks.filter { r in !dlLinks.contains { near($0, r) } }
        out["links"] = dlLinks.count
        let linksOK = unmatched.isEmpty
        if !linksOK {
            out["links_pdf"] = pdfLinks.count
            out["links_differ"] = unmatched.prefix(6).map { String(format: "%.1f %.1f %.1f %.1f", $0.minX, $0.minY, $0.maxX, $0.maxY) }.joined(separator: " | ")
        }
        let pass = pixelsOK && linksOK
        out["pass"] = pass
        out["shown"] = !list.fallback
        if !pass && !list.fallback { failed += 1 }
        if let pngDir, !pass || list.vector {
            writePNG(a, "\(pngDir)/p\(number)-pdf.png")
            writePNG(b, "\(pngDir)/p\(number)-dl.png")
            if !pass, let image = d.image(width: a.width, height: a.height) {
                writePNG(image, "\(pngDir)/p\(number)-diff.png")
            }
        }
    }
    exit(failed > 0 ? 1 : 0)
}

/// The source position the engine recorded for each line of a display list, checked against the
/// source: "ok" when the line's first long word is on that line, else where it actually is.
func sources(_ args: [String]) {
    let fonts = try! FontTable(data: readData(args[3]))
    let list = try! DisplayList(data: readData(args[2]), fonts: fonts)
    let root = URL(fileURLWithPath: args[4])
    let text = SourcePage(list: list, number: 1).text
    var cache: [String: [String]] = [:]
    func lines(_ path: String) -> [String] {
        if let l = cache[path] { return l }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
        let l = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        cache[path] = l
        return l
    }
    var ok = 0, bad = 0
    for line in text.lines {
        let s = text.string(line.range)
        guard let src = text.glyphs[line.range.lowerBound...].first(where: { $0.source != nil })?.source,
              fonts.files.indices.contains(src.file) else { print("  -      | \(s.prefix(70))"); continue }
        let file = fonts.files[src.file]
        let words = s.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 5 }
        guard let word = words.first else { continue }
        let source = lines(file)
        let at = source.indices.filter { source[$0].contains(word) }.map { $0 + 1 }
        let verdict = at.contains(src.line) ? "ok" : "BAD, \(word) is on \(at.prefix(4).map(String.init).joined(separator: ","))"
        if at.contains(src.line) { ok += 1 } else { bad += 1 }
        print("\((file as NSString).lastPathComponent):\(src.line) \(verdict) | \(s.prefix(60))")
    }
    print("ok \(ok), bad \(bad)")
}

/// Each line's first long word, clicked as VellumView.sourceClick does (PDF points from the
/// page's top-left), sent to `synctex edit`: is the word on the line it returns, or near it?
func synccheck(_ args: [String]) {
    let pdf = URL(fileURLWithPath: args[2]).standardizedFileURL
    let number = Int(args[3])!
    let page = open(pdf.path).pages[number - 1]
    let text = page.text
    let media = page.mediaBox
    var exact = 0, near = 0, bad = 0
    for line in text.lines {
        guard let k = line.range.first(where: { i in
            let w = text.wordRange(around: i)
            return text.string(w).count >= 6 && text.string(w).allSatisfy(\.isLetter)
        }) else { continue }
        let w = text.wordRange(around: k)
        let word = text.string(w)
        let r = text.glyphs[k].rect
        let x = r.midX - media.minX, y = media.maxY - r.midY
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/Library/TeX/texbin/synctex")
        p.arguments = ["edit", "-o", "\(number):\(x):\(y):\(pdf.path)"]
        p.currentDirectoryURL = pdf.deletingLastPathComponent()
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try! p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var input: String?, ln: Int?
        for l in out.split(separator: "\n") {
            if l.hasPrefix("Input:"), input == nil { input = String(l.dropFirst(6)) }
            if l.hasPrefix("Line:"), ln == nil { ln = Int(l.dropFirst(5)) }
        }
        guard let input, let ln else { print("no answer | \(word)"); bad += 1; continue }
        let src = ((try? String(contentsOfFile: input, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        let at = src.indices.filter { src[$0].contains(word) }.map { $0 + 1 }
        let d = at.map { abs($0 - ln) }.min() ?? 9999
        let v = d == 0 ? "ok" : d <= 3 ? "near (\(d))" : "BAD (word on \(at.prefix(3)))"
        if d == 0 { exact += 1 } else if d <= 3 { near += 1 } else { bad += 1 }
        print("\((input as NSString).lastPathComponent):\(ln) \(v) | \(word) | \(text.string(line.range).prefix(50))")
    }
    print("exact \(exact), within 3 lines \(near), wrong \(bad)")
}
