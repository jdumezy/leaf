import CoreGraphics
import Foundation

/// The dark-page transform as one pass over the pixels of the light rendering, equal to the
/// blend-mode version wherever the page content is opaque:
///   invert (difference with white) → hue of the original (PDF "Hue" blend: SetLum(SetSat(Cs,
///   Sat(Cb)), Lum(Cb)) with Cb = 1 − Cs, which is SetLum(Cs − min(Cs), 1 − Lum(Cs))) → clamp to
///   [#1E1E1E, #DBDBDB] (lighten, darken). Grey pixels (almost all of a page) take a table lookup.
/// Only partly transparent coloured content (antialiased edges of coloured text, translucent
/// fills) differs slightly: the hue is taken fully instead of in proportion to the coverage.
public enum DarkFilter {
    static let lo: UInt8 = 30, hi: UInt8 = 219   // 0.118 and 0.86 of 255
    static let table: [UInt32] = (0..<256).map { v -> UInt32 in
        let x = UInt32(min(max(255 - v, Int(lo)), Int(hi)))
        return 0xFF00_0000 | x << 16 | x << 8 | x
    }

    /// `context` is a 32-bit BGRA (premultiplied first, little endian), opaque bitmap context.
    /// With `rects` (pixels, CG coordinates: origin at the bottom-left), only their union changes,
    /// each pixel once.
    public static func apply(_ context: CGContext, rects: [CGRect]? = nil) {
        guard let base = context.data else { return }
        let width = context.width, height = context.height, bpr = context.bytesPerRow
        // Memory row y → x ranges to filter.
        func spans(_ y: Int) -> [Range<Int>] {
            guard let rects else { return [0..<width] }
            let cgY = CGFloat(height - y) - 0.5
            let ranges = rects.filter { cgY >= $0.minY && cgY < $0.maxY }
                .map { max(0, Int($0.minX))..<min(width, Int($0.maxX)) }.filter { !$0.isEmpty }
                .sorted { $0.lowerBound < $1.lowerBound }
            var merged: [Range<Int>] = []
            for r in ranges {
                if let last = merged.last, r.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
                } else {
                    merged.append(r)
                }
            }
            return merged
        }
        var y0All = 0, y1All = height
        if let rects {
            let u = rects.reduce(CGRect.null) { $0.union($1) }
            guard !u.isNull else { return }
            y0All = max(0, height - Int(u.maxY.rounded(.up)))
            y1All = min(height, height - Int(u.minY.rounded(.down)))
            guard y0All < y1All else { return }
        }
        let rowsTotal = y1All - y0All
        let bands = min(8, max(1, rowsTotal / 64))
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            let y0 = y0All + rowsTotal * band / bands, y1 = y0All + rowsTotal * (band + 1) / bands
            table.withUnsafeBufferPointer { lut in
                for y in y0..<y1 {
                    let row = (base + y * bpr).assumingMemoryBound(to: UInt32.self)
                    for span in spans(y) { for x in span {
                        let p = row[x]
                        let b = p & 0xFF, g = (p >> 8) & 0xFF, r = (p >> 16) & 0xFF
                        if r == g && g == b {
                            row[x] = lut[Int(b)]
                        } else {
                            row[x] = colour(r, g, b)
                        }
                    } }
                }
            }
        }
    }

    @inline(__always)
    static func colour(_ r8: UInt32, _ g8: UInt32, _ b8: UInt32) -> UInt32 {
        let r = Float(r8) / 255, g = Float(g8) / 255, b = Float(b8) / 255
        let mn = min(r, g, b)
        // SetSat(Cs, Sat(Cb)) with Sat(Cb) = Sat(Cs): the colour moved down to a zero minimum.
        var cr = r - mn, cg = g - mn, cb = b - mn
        // SetLum(…, Lum(Cb)) with Lum(Cb) = 1 − Lum(Cs).
        let target = 1 - (0.3 * r + 0.59 * g + 0.11 * b)
        let d = target - (0.3 * cr + 0.59 * cg + 0.11 * cb)
        cr += d; cg += d; cb += d
        // ClipColor
        let l = 0.3 * cr + 0.59 * cg + 0.11 * cb
        let n = min(cr, cg, cb), x = max(cr, cg, cb)
        if n < 0 {
            let k = l / (l - n)
            cr = l + (cr - l) * k; cg = l + (cg - l) * k; cb = l + (cb - l) * k
        }
        if x > 1 {
            let k = (1 - l) / (x - l)
            cr = l + (cr - l) * k; cg = l + (cg - l) * k; cb = l + (cb - l) * k
        }
        @inline(__always) func q(_ v: Float) -> UInt32 {
            UInt32(min(max((v * 255).rounded(), Float(lo)), Float(hi)))
        }
        return 0xFF00_0000 | q(cr) << 16 | q(cg) << 8 | q(cb)
    }
}
