import CoreGraphics
import Foundation

/// Light or dark page, measured once per page content.
enum Lightness {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [Int: Bool] = [:]

    static func isLight(_ page: SourcePage) -> Bool {
        let key = page.fingerprint
        lock.lock()
        if key != 0, let v = known[key] { lock.unlock(); return v }
        lock.unlock()
        let light = averageLuminance(page) > 0.45
        lock.lock()
        if known.count > 4096 { known.removeAll() }
        if key != 0 { known[key] = light }
        lock.unlock()
        return light
    }

    /// Mean brightness of the page's media box, measured on a 24×24 rendering.
    static func averageLuminance(_ page: SourcePage) -> CGFloat {
        let n = 24
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return 1 }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
        let b = page.mediaBox
        guard b.width > 0, b.height > 0 else { return 1 }
        ctx.scaleBy(x: CGFloat(n) / b.width, y: CGFloat(n) / b.height)
        ctx.translateBy(x: -b.minX, y: -b.minY)
        page.drawContent(in: ctx)
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        for i in 0..<(n * n) { sum += Int(pixels[i]) }
        return CGFloat(sum) / CGFloat(n * n * 255)
    }
}
