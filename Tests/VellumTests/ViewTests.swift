import AppKit
import Metal
import QuartzCore
import XCTest
@testable import Vellum

@MainActor
final class ViewTests: XCTestCase {
    func loaded(_ name: String) throws -> (VellumView, Data) {
        let data = try Fixtures.data(name)
        let view = makeView()
        loadSync(view, data)
        return (view, data)
    }

    func testFirstLoadFitsWidthAndRendersVisiblePages() throws {
        let (view, _) = try loaded(Fixtures.article)
        XCTAssertTrue(view.fitsWidth)
        XCTAssertEqual(view.zoom, (800 - 32) / 612, accuracy: 1e-6)
        XCTAssertEqual(view.pages.count, 4)
        waitSharp(view, pages: [0, 1])
        XCTAssertNotNil(view.layerContents(0))
        XCTAssertEqual(view.shownKey(0)?.pixelWidth, Int((view.pageFrames[0].width * 2).rounded()))
    }

    func testHitTestingMapsToPageCoordinates() throws {
        let (view, _) = try loaded(Fixtures.article)
        let f = view.pageFrames[2]
        let (i, p) = try XCTUnwrap(view.pagePoint(CGPoint(x: f.midX, y: f.minY + f.height * 0.25)))
        XCTAssertEqual(i, 2)
        XCTAssertEqual(p.x, 306, accuracy: 0.5)
        XCTAssertEqual(p.y, 792 * 0.75, accuracy: 0.5)
        let r = view.documentRect(CGRect(x: 72, y: 700, width: 100, height: 10), page: 2)
        XCTAssertEqual(r.minX, f.minX + 72 * view.zoom, accuracy: 0.5)
        XCTAssertEqual(r.minY, f.minY + (792 - 710) * view.zoom, accuracy: 0.5)
        XCTAssertEqual(r.height, 10 * view.zoom, accuracy: 0.01)
        // Between pages: nearest page only when asked.
        XCTAssertNil(view.pagePoint(CGPoint(x: f.midX, y: f.maxY + 4), nearest: false))
        XCTAssertEqual(view.pagePoint(CGPoint(x: f.midX, y: f.maxY + 4))?.0, 2)
    }

    /// A live page replaces only its page, with one swap to the complete new image; the other
    /// pages' layers are not touched, and nothing is ever blank.
    func testLivePageSwapsOnlyItsPage() throws {
        let (view, _) = try loaded(Fixtures.article)
        waitSharp(view, pages: [0, 1])
        spin { view.isRenderingIdle }
        let count = view.pages.count
        let before = (0..<count).map { view.layerContents($0) as AnyObject? }
        var swaps: [Int] = []
        var blank = false
        view.onSwap = { i in swaps.append(i); if view.layerContents(i) == nil { blank = true } }
        let edit = try Fixtures.data(Fixtures.articleEdit)
        var applied: Bool?
        view.apply(page: 1, data: edit) { applied = $0 }
        spin { applied != nil }
        XCTAssertEqual(applied, true)
        XCTAssertEqual(swaps, [0])   // rendered before the swap: one atomic swap, no intermediate image
        XCTAssertFalse(blank)
        XCTAssertFalse(view.layerContents(0) as AnyObject === before[0])
        for i in 1..<count { XCTAssertTrue(view.layerContents(i) as AnyObject === before[i], "page \(i + 1) touched") }
        XCTAssertEqual(view.shownKey(0)?.content.fingerprint, try Fixtures.document(Fixtures.articleEdit).pages[0].fingerprint)
        // The same page again: nothing to do.
        swaps = []
        view.apply(page: 1, data: edit) { applied = $0 }
        applied = nil
        spin { applied != nil }
        XCTAssertEqual(applied, false)
        XCTAssertEqual(swaps, [])
    }

    func testRestoreDocumentPositionInAnotherPane() throws {
        let (first, _) = try loaded(Fixtures.article)
        first.setZoom(1.7)
        first.scrollView.contentView.scroll(to: CGPoint(x: 20, y: 900))
        let position = try XCTUnwrap(first.position)
        let (second, _) = try loaded(Fixtures.article)
        second.restore(position)
        XCTAssertFalse(second.fitsWidth)
        XCTAssertEqual(second.zoom, first.zoom)
        XCTAssertEqual(second.visibleArea.minX, first.visibleArea.minX, accuracy: 0.5)
        XCTAssertEqual(second.visibleArea.minY, first.visibleArea.minY, accuracy: 0.5)
    }

    func testFullReloadKeepsUnchangedPagesZoomAndPosition() throws {
        let (view, _) = try loaded(Fixtures.article)
        waitSharp(view, pages: [0, 1])
        view.setZoom(1.7)
        spin(timeout: 0.5) { false }
        spin { view.isRenderingIdle }
        XCTAssertFalse(view.fitsWidth)
        view.scrollView.contentView.scroll(to: CGPoint(x: 20, y: 900))
        spin(timeout: 0.3) { false }
        spin { view.isRenderingIdle }
        let origin = view.scrollView.contentView.bounds.origin
        let count = view.pages.count
        let before = (0..<count).map { view.layerContents($0) as AnyObject? }
        let edit = try Fixtures.data(Fixtures.articleEdit)
        loadSync(view, edit, keepPosition: true)
        XCTAssertEqual(view.zoom, 1.7, accuracy: 1e-9)
        XCTAssertFalse(view.fitsWidth)
        XCTAssertEqual(view.scrollView.contentView.bounds.origin.y, origin.y, accuracy: 0.5)
        for i in 1..<count { XCTAssertTrue(view.layerContents(i) as AnyObject === before[i], "page \(i + 1) touched") }
        // Page 1 changed: it keeps its old image until the new one is ready, then swaps.
        XCTAssertNotNil(view.layerContents(0))
        // ⌘0 fits again.
        view.fitToWidth()
        XCTAssertEqual(view.zoom, (800 - 32) / 612, accuracy: 1e-6)
    }

    func testResizeScalesThenSharpens() throws {
        let (view, _) = try loaded(Fixtures.article)
        waitSharp(view, pages: [0])
        let old = view.shownKey(0)
        view.sizeOverride = CGSize(width: 600, height: 1000)
        view.sizeChanged()
        XCTAssertEqual(view.zoom, (600 - 32) / 612, accuracy: 1e-6)
        // Right after the resize the previous image is still shown (scaled), never nothing.
        XCTAssertEqual(view.shownKey(0), old)
        XCTAssertNotNil(view.layerContents(0))
        waitSharp(view, pages: [0])
        XCTAssertEqual(view.shownKey(0)?.pixelWidth, Int((view.pageFrames[0].width * 2).rounded()))
    }

    /// PDF-only layout on a Retina display: a handful of page images exceeds the cache budget.
    /// Every page on screen must still end up sharp, and rendering must come to rest.
    func testWidePanesStaySharpWithinTheCacheBudget() throws {
        let view = makeView()
        loadSync(view, Fixtures.makePDF(pages: (0..<45).map { [("Page \($0)", CGPoint(x: 72, y: 700))] }))
        waitSharp(view, pages: [0])
        func check(_ context: String) {
            let shown = view.columns.pages(in: view.visibleArea)
            func sharp() -> Bool {
                !view.isSettling && shown.allSatisfy { view.shownKey($0) == view.fullKeys($0, visible: nil)[0] }
            }
            spin(timeout: 5) { sharp() && view.isRenderingIdle }
            XCTAssertTrue(sharp(), "\(context): blurry page in \(shown)")
            XCTAssertTrue(view.isRenderingIdle, "\(context): still rendering")
            XCTAssertLessThanOrEqual(view.cache.bytes, view.cache.budget, context)
        }
        func resize(_ width: CGFloat) {
            view.sizeOverride = CGSize(width: width, height: 1000)
            view.sizeChanged()
        }
        resize(1650)
        check("wide")
        for page in [1, 2, 3, 4, 5, 6, 44, 20, 0] {
            view.scroll(to: CGPoint(x: 0, y: view.pageFrames[page].minY))
            view.updateRenders()
            check("page \(page)")
        }
        resize(800)
        check("split")
        resize(1650)
        check("wide again")
    }

    /// Eight documents open at once: the windows share one budget. Hidden ones keep the page they
    /// show sharp, the longest unseen fall back to small images, and any is sharp once it is back.
    func testManyWindowsShareTheBudget() throws {
        let data = Fixtures.makePDF(pages: (0..<45).map { [("Page \($0)", CGPoint(x: 72, y: 700))] })
        let budget = RenderBudget(total: 512 << 20)
        let views = (0..<8).map { _ in makeView(width: 1650) }
        func sharp(_ view: VellumView) -> Bool {
            view.columns.pages(in: view.visibleArea).allSatisfy { view.shownKey($0) == view.fullKeys($0, visible: nil)[0] }
        }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(VellumView.settleDelay * 2))   // the zoom's last update
            spin { views.allSatisfy { $0.isRenderingIdle && !$0.isSettling } }
        }
        for view in views {
            view.share(budget)
            loadSync(view, data)
            view.scroll(to: CGPoint(x: 0, y: view.pageFrames[20].minY))
            view.updateRenders()
        }
        for view in views.dropLast() { view.setOnScreen(false) }
        budget.update()
        settle()
        XCTAssertTrue(sharp(views[7]))
        XCTAssertEqual(views[7].cache.budget, RenderBudget.most)
        XCTAssertTrue(sharp(views[6]), "the window seen last stays sharp")
        XCTAssertEqual(views[6].detail, .screen)
        XCTAssertEqual(views[0].detail, .small)
        XCTAssertNotNil(views[0].layerContents(20))
        XCTAssertLessThanOrEqual(views.reduce(0) { $0 + $1.cache.bytes }, 550 << 20)
        // Back on screen: sharp again, and never blank on the way.
        views[0].onSwap = { [unowned view = views[0]] i in XCTAssertNotNil(view.layerContents(i)) }
        views[0].setOnScreen(true)
        XCTAssertNotNil(views[0].layerContents(20))
        settle()
        XCTAssertTrue(sharp(views[0]))
        XCTAssertTrue(sharp(views[7]))
        // Short of memory: hidden windows keep small images only.
        budget.isShortOfMemory = true
        settle()
        XCTAssertTrue(views[1...6].allSatisfy { $0.detail == .small })
        XCTAssertTrue(sharp(views[7]))
        budget.isShortOfMemory = false
        settle()
        XCTAssertEqual(views[6].detail, .screen)
        withExtendedLifetime(views) {}
    }

    func testDarkToggleSwapsCompleteImages() throws {
        let (view, _) = try loaded(Fixtures.article)
        waitSharp(view, pages: [0, 1])
        var blank = false
        view.onSwap = { i in if view.layerContents(i) == nil { blank = true } }
        view.dark = true
        XCTAssertNotNil(view.layerContents(0))
        spin { view.shownKey(0)?.dark == true && view.shownKey(1)?.dark == true }
        XCTAssertEqual(view.shownKey(0)?.dark, true)
        XCTAssertFalse(blank)
    }

    /// ⌘F in the PDF: case and ligatures ignored, phrases across spaces, cycling with next/previous.
    func testFindInPDF() throws {
        let (view, _) = try loaded(Fixtures.article)
        let (results, current) = view.find("EFFICIENT")
        // "Efficient drawing" and "efficient" (an ffi ligature) in paragraph B, at least.
        XCTAssertGreaterThanOrEqual(results.count, 2)
        XCTAssertEqual(current, 0)
        let first = results[0]
        XCTAssertEqual(view.pages[first.page].source.text.string(first.range).lowercased(), "efficient")
        XCTAssertEqual(view.find("same   document many").results.count, view.find("same document many").results.count)
        XCTAssertGreaterThanOrEqual(view.find("same document many").results.count, 1)
        _ = view.find("efficient")
        XCTAssertEqual(view.findNext(), 1)
        XCTAssertEqual(view.findNext(backwards: true), 0)
        XCTAssertEqual(view.findNext(backwards: true), results.count - 1)
        XCTAssertTrue(view.find("zzzz-not-in-the-text").results.isEmpty)
        view.clearFind()
        XCTAssertNil(view.findNext())
    }

    func testSourceClickAndSelection() throws {
        let (view, _) = try loaded(Fixtures.article)
        let text = view.pages[0].source.text
        let index = try XCTUnwrap(glyphIndex(of: "Fixture", in: text))
        let glyph = text.glyphs[index].rect
        let point = view.documentRect(glyph, page: 0)
        var click: SourceClick?
        view.onSourceClick = { click = $0 }
        view.sourceClick(at: CGPoint(x: point.midX, y: point.midY))
        XCTAssertEqual(click?.page, 0)
        XCTAssertEqual(click?.word, "Fixture")
        XCTAssertEqual(try XCTUnwrap(click?.y), 792 - Double(glyph.midY), accuracy: 1)

        var selection: VellumSelection?
        var rect: CGRect?
        view.onSelection = { selection = $0 }
        view.onSelectionRect = { rect = $0 }
        view.select(page: 0, range: index..<(index + 7))
        XCTAssertEqual(selection?.text, "Fixture")
        XCTAssertEqual(view.selectedText, "Fixture")
        XCTAssertEqual(selection?.page, 0)
        XCTAssertEqual(try XCTUnwrap(selection?.x), Double(glyph.minX) + 1, accuracy: 0.5)
        XCTAssertNotNil(rect)
        // A live update of another page keeps the selection; of its page clears it.
        let edit = try Fixtures.data(Fixtures.articleEdit)
        var done: Bool?
        view.apply(page: 2, data: edit) { done = $0 }
        spin { done != nil }
        XCTAssertEqual(selection?.text, "Fixture")
        XCTAssertNotNil(rect)
        done = nil
        view.apply(page: 1, data: edit) { done = $0 }
        spin { done != nil }
        XCTAssertNil(selection)
        XCTAssertNil(rect)
    }

    func testSelectionBubbleTracksVisibleInkAndClearsOnMouseDown() throws {
        let view = makeView(height: 300)
        let data = Fixtures.makePDF(pages: [[("First", CGPoint(x: 70, y: 720)),
                                            ("Last", CGPoint(x: 70, y: 110))], []])
        loadSync(view, data)
        var rect: CGRect?
        var text: String?
        view.onSelectionRect = { rect = $0 }
        view.onSelection = { text = $0?.text }
        view.select(page: 0, range: 0..<9)
        let top = try XCTUnwrap(rect)
        view.setZoom(view.zoom * 1.2, at: .zero)
        XCTAssertGreaterThan(try XCTUnwrap(rect).width, top.width)
        view.fitToWidth()
        view.scroll(to: CGPoint(x: 0, y: 400))
        XCTAssertNil(rect)
        XCTAssertNotNil(text)
        view.scroll(to: CGPoint(x: 0, y: 750))
        XCTAssertNotEqual(try XCTUnwrap(rect), top)
        for y in [view.pageFrames[0].maxY - 5, view.pageFrames[0].maxY + 4] {
            view.select(page: 0, range: 5..<9)
            XCTAssertNotNil(rect)
            view.beginSelection(at: CGPoint(x: 10, y: y))
            XCTAssertNil(rect)
            XCTAssertNil(text)
            view.endSelection()
            XCTAssertNil(rect)
        }
    }

    func testSelectionInvalidationOnFocusEscapeModesAndReplacement() throws {
        let (view, data) = try loaded(Fixtures.article)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        var rect: CGRect?
        var selection: VellumSelection?
        view.onSelectionRect = { rect = $0 }
        view.onSelection = { selection = $0 }
        let actions: [() -> Void] = [
            { view.keyDown(with: escape) }, { _ = view.canvas.resignFirstResponder() },
            { view.dark.toggle() }, { loadSync(view, data) }, { view.setReadingMode(true) }
        ]
        for action in actions {
            view.select(page: 0, range: 0..<7)
            XCTAssertNotNil(rect)
            XCTAssertNotNil(selection)
            action()
            XCTAssertNil(rect)
            XCTAssertNil(selection)
            XCTAssertNil(view.selectedText)
        }
    }

    func testVisibleForwardTargetDoesNotScroll() throws {
        let (view, _) = try loaded(Fixtures.article)
        view.scroll(to: CGPoint(x: 0, y: 160))
        let before = view.visibleArea
        view.reveal(page: 1, rectFromTop: CGRect(x: 100, y: 440, width: 25, height: 10))
        XCTAssertEqual(view.visibleArea, before)
    }

    func testRevealScrollsToTheTarget() throws {
        let (view, _) = try loaded(Fixtures.article)
        view.reveal(page: 3, rectFromTop: CGRect(x: 100, y: 400, width: 50, height: 10))
        let f = view.pageFrames[2]
        let y = view.scrollView.contentView.bounds.origin.y
        // 80 pt above the target is at the top of the view.
        XCTAssertEqual(y, f.minY + (400 - 10 - 80) * view.zoom, accuracy: 2)
    }

    func testReadingModeShowsColumnsAndMapsBack() throws {
        let (view, _) = try loaded(Fixtures.twoColumn)
        let count = view.pages.count
        view.setZoom(1.3)
        view.setReadingMode(true)
        spin { view.pages.count > count }
        XCTAssertTrue(view.fitsWidth)
        XCTAssertGreaterThan(view.pages.count, count)
        // A point on a column page maps into its crop on the source page.
        let i = try XCTUnwrap(view.pages.indices.first { view.pages[$0].geometry.crop.width < 300 })
        let f = view.pageFrames[i]
        let (j, p) = try XCTUnwrap(view.pagePoint(CGPoint(x: f.midX, y: f.midY)))
        XCTAssertEqual(j, i)
        XCTAssertTrue(view.pages[i].geometry.crop.insetBy(dx: -1, dy: -1).contains(p))
        let page = view.pages[i]
        let box = page.source.mediaBox
        let target = CGRect(x: p.x - box.minX, y: box.maxY - p.y, width: 8, height: 8)
        view.reveal(page: page.sourceIndex + 1, rectFromTop: target)
        XCTAssertTrue(view.visibleArea.contains(CGPoint(x: f.midX, y: f.midY)))
        view.setReadingMode(false)
        spin { view.pages.count == count }
        XCTAssertEqual(view.pages.count, count)
    }
}

/// Composites a layer tree like Vellum's with CARenderer (Metal, off screen): IOSurface and CGImage
/// contents show upright in the flipped page canvas, at the frame they were given.
@MainActor
final class CompositeTests: XCTestCase {
    func testContentsAreUprightInFlippedCanvas() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal") }
        // A page whose top half is red and bottom half blue.
        let data = Fixtures.makePDF(pages: [[]], size: CGSize(width: 100, height: 200), extra: { ctx, _ in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 100, width: 100, height: 100))
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        })
        let page = try XCTUnwrap(VellumDocument(data: data)).pages[0]
        let d = DisplayPage(source: page, sourceIndex: 0, geometry: page.geometry)
        for backing in [Renderer.Backing.surface, .image] {
            let image = try XCTUnwrap(Renderer.render(d, pixelWidth: 100, pixelHeight: 200, dark: false, backing: backing))
            let root = CALayer()
            root.isGeometryFlipped = true
            root.frame = CGRect(x: 0, y: 0, width: 120, height: 220)
            root.backgroundColor = CGColor(gray: 0.5, alpha: 1)
            let layer = PageLayer()
            layer.shadowOpacity = 0
            layer.place(CGRect(x: 10, y: 10, width: 100, height: 200))
            root.addSublayer(layer)
            // A green marker at y 0…5 of the flipped canvas: the top of the screen in a flipped view.
            let marker = CALayer()
            marker.backgroundColor = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
            marker.frame = CGRect(x: 0, y: 0, width: 120, height: 5)
            root.addSublayer(marker)
            let key = RenderKey(content: d.key, pixelWidth: 100, pixelHeight: 200, dark: false, tile: nil)
            layer.show(base: key, image: image, tiles: [])

            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 120, height: 220, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .managed
            let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let queue = try XCTUnwrap(device.makeCommandQueue())
            let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                    kCARendererMetalCommandQueue: queue])
            renderer.layer = root
            renderer.bounds = root.frame
            CATransaction.flush()
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.synchronize(resource: texture)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            var px = [UInt8](repeating: 0, count: 120 * 220 * 4)
            texture.getBytes(&px, bytesPerRow: 120 * 4, from: MTLRegionMake2D(0, 0, 120, 220), mipmapLevel: 0)
            func bgra(_ x: Int, _ y: Int) -> (Int, Int, Int) {
                let i = (y * 120 + x) * 4
                return (Int(px[i + 2]), Int(px[i + 1]), Int(px[i]))
            }
            // Which texture row is the screen's top: the side with the marker.
            let markerAtRow0 = bgra(60, 2).1 > 200
            XCTAssertTrue(markerAtRow0 || bgra(60, 217).1 > 200, "marker not found")
            func screen(_ y: Int) -> (Int, Int, Int) { bgra(60, markerAtRow0 ? y : 219 - y) }
            let top = screen(40), bottom = screen(180)
            XCTAssertGreaterThan(top.0, 200, "\(backing): top of the page should be red, got \(top)")
            XCTAssertLessThan(top.2, 60, "\(backing)")
            XCTAssertGreaterThan(bottom.2, 200, "\(backing): bottom should be blue, got \(bottom)")
        }
    }
}
