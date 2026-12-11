import AppKit
import Foundation
import Vellum

/// Render time of every page (IOSurface and CGImage backings, light and dark), then text extraction.
func pages(_ args: [String]) {
    let t0 = now()
    let data = readData(args[2])
    let doc = VellumDocument(data: data)!
    print("open+fingerprint \(doc.pages.count) pages: \(ms(now() - t0))")
    for backing in [Renderer.Backing.surface, .image] {
        for dark in [false, true] {
            var times: [Double] = []
            for (i, p) in doc.pages.enumerated() {
                let display = DisplayPage(source: p, sourceIndex: i, geometry: p.geometry)
                let size = p.geometry.size
                let w = Int(size.width * 2.6), h = Int(size.height * 2.6)
                let t = now()
                _ = Renderer.render(display, pixelWidth: w, pixelHeight: h, dark: dark, backing: backing)
                times.append(now() - t)
            }
            print("render \(backing) \(dark ? "dark" : "light") at 2.6 px/pt: \(stats(times))")
        }
    }
    var texts: [Double] = []
    for p in VellumDocument(data: data)!.pages {
        let t = now(); _ = p.text; texts.append(now() - t)
    }
    print("text extraction per page: \(stats(texts))")
}

/// Opening a document in a new view: the first image on screen, then every visible page sharp.
func firstPaint(_ args: [String]) {
    let url = URL(fileURLWithPath: args[2])
    let runs = args.count > 3 ? Int(args[3]) ?? 5 : 5
    var firsts: [Double] = [], sharps: [Double] = [], mains: [Double] = [], memory: [Int] = []
    for _ in 0..<runs {
        let view = makeView()
        var first: Double?
        let t0 = now()
        view.onSwap = { _ in if first == nil { first = now() - t0 } }
        view.load(url: url, keepPosition: false)
        // Sharp: every visible page shows an image at its on-screen size.
        func sharp() -> Bool {
            let frames = view.pageFrames
            guard !frames.isEmpty else { return false }
            let visible = frames.indices.filter { frames[$0].minY < 1000 }
            return visible.allSatisfy { view.shownKey($0)?.pixelWidth == Int((frames[$0].width * 2).rounded()) }
        }
        spin(until: sharp)
        sharps.append(now() - t0)
        firsts.append(first ?? .nan)
        mains.append(view.totalMainThreadTime)
        // Let the low-resolution images of the other pages finish, then measure memory.
        spin(until: { false }, timeout: 1.5)
        memory.append(view.cache.bytes)
        print("  memory: cache \(view.cache.count) images, \(view.cache.bytes >> 20) MB")
    }
    print("first image on screen: \(stats(firsts))")
    print("visible pages sharp: \(stats(sharps))")
    print("main thread total until sharp: \(stats(mains))")
    print("render cache after 1.5 s: median \(memory.sorted()[memory.count / 2] >> 20) MB")
}

/// Simulates the live engine: alternately sends page `n` of the edited and of the base PDF, and
/// measures until the new image is on the layer.
func live(_ args: [String]) {
    let base = readData(args[2]), edit = readData(args[3])
    let n = Int(args[4])!
    let runs = args.count > 5 ? Int(args[5]) ?? 30 : 30
    let view = makeView()
    view.dark = args.contains("--dark")
    if args.contains("--image") { Renderer.backing = .image }
    var loaded = false
    view.load(data: base, keepPosition: false) { loaded = true }
    spin(until: { loaded })
    view.updateRenders()
    spin(until: { view.shownKey(n - 1)?.pixelWidth ?? 0 > 1000 })
    var totals: [Double] = [], mains: [Double] = []
    for r in 0..<runs {
        let data = r % 2 == 0 ? edit : base
        var swapped = false
        view.onSwap = { i in if i == n - 1 { swapped = true } }
        let t0 = now()
        view.apply(page: n, data: data)
        spin(until: { swapped })
        totals.append(now() - t0)
        mains.append(view.lastMainThreadTime)
    }
    print("live page \(n): data → on layer: \(stats(totals))")
    print("main thread per update: \(stats(mains))")
    print("phases (last run): \(view.lastLiveTimings)")
    print("cache: \(view.cache.count) images, \(view.cache.bytes >> 20) MB")
}

/// Live updates as display lists: alternately page `n` of the edited and of the base PDF,
/// converted to display lists; each update redraws only the changed lines.
func displayListLive(_ args: [String]) {
    let baseDoc = open(args[2]), editDoc = open(args[3])
    let n = Int(args[4])!
    let runs = args.count > 5 ? Int(args[5]) ?? 30 : 30
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vellum-bench-fonts")
    let a = DisplayListBuilder.build(baseDoc.pages[n - 1], fontDirectory: dir, resolve: kpsewhich)!
    let b = DisplayListBuilder.build(editDoc.pages[n - 1], fontDirectory: dir, startingFontID: 1000, resolve: kpsewhich)!
    let fonts = FontTable(fonts: Array(a.fonts.fonts.values) + Array(b.fonts.fonts.values), files: ["main.tex"])
    let lists = [a.list, b.list].map { DisplayList(size: $0.size, lines: $0.lines, ops: $0.ops, fonts: fonts).encoded() }
    let view = makeView()
    view.dark = args.contains("--dark")
    var loaded = false
    view.load(url: URL(fileURLWithPath: args[2]), keepPosition: false) { loaded = true }
    spin(until: { loaded })
    view.updateRenders()
    spin(until: { view.shownKey(n - 1)?.pixelWidth ?? 0 > 1000 })
    view.setFontTable(fonts)
    var done = false
    view.apply(page: n, displayList: lists[0]) { _ in done = true }
    spin(until: { done })
    print("first list (full render): \(view.lastLiveTimings)")
    var totals: [Double] = [], mains: [Double] = [], fractions: [Double] = []
    for r in 0..<runs {
        var swapped = false
        view.onSwap = { i in if i == n - 1 { swapped = true } }
        let t0 = now()
        view.apply(page: n, displayList: lists[(r + 1) % 2])
        spin(until: { swapped })
        totals.append(now() - t0)
        mains.append(view.lastMainThreadTime)
        fractions.append(view.lastDamageFraction ?? 1)
    }
    print("display list page \(n): data → on layer: \(stats(totals))")
    print("main thread per update: \(stats(mains))")
    print("damaged fraction of the page: median \(fractions.sorted()[fractions.count / 2])")
    print("phases (last run): \(view.lastLiveTimings)")
}
