import CoreGraphics
import Foundation

/// A fingerprint of what a page draws, independent of the PDF's object numbering: the content
/// stream(s), the boxes, the fonts by name, the form and image XObjects it uses, and its
/// annotations. Equal fingerprints mean the page looks the same, so it need not be redrawn.
public enum PageFingerprint {
    public static func one(_ document: CGPDFDocument, page number: Int) -> Int? {
        guard let page = document.page(at: number), let dict = page.dictionary else { return nil }
        var h = Hasher()
        for box in [CGPDFBox.mediaBox, .cropBox] {
            let r = page.getBoxRect(box)
            h.combine(r.minX); h.combine(r.minY); h.combine(r.width); h.combine(r.height)
        }
        h.combine(page.rotationAngle)
        var stream: CGPDFStreamRef?
        var array: CGPDFArrayRef?
        if CGPDFDictionaryGetStream(dict, "Contents", &stream), let stream {
            combine(stream, into: &h)
        } else if CGPDFDictionaryGetArray(dict, "Contents", &array), let array {
            for i in 0..<CGPDFArrayGetCount(array) {
                var part: CGPDFStreamRef?
                if CGPDFArrayGetStream(array, i, &part), let part { combine(part, into: &h) }
            }
        }
        var resources: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources {
            var xobjects: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects {
                var parts: [(String, Int)] = []
                CGPDFDictionaryApplyBlock(xobjects, { key, value, _ in
                    var s: CGPDFStreamRef?
                    if CGPDFObjectGetValue(value, .stream, &s), let s {
                        var x = Hasher()
                        combine(s, into: &x)
                        parts.append((String(cString: key), x.finalize()))
                    }
                    return true
                }, nil)
                for (key, value) in parts.sorted(by: { $0.0 < $1.0 }) { h.combine(key); h.combine(value) }
            }
            var fonts: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts {
                var parts: [(String, String)] = []
                CGPDFDictionaryApplyBlock(fonts, { key, value, _ in
                    var d: CGPDFDictionaryRef?
                    var name: UnsafePointer<CChar>?
                    if CGPDFObjectGetValue(value, .dictionary, &d), let d, CGPDFDictionaryGetName(d, "BaseFont", &name), let name {
                        parts.append((String(cString: key), String(cString: name)))
                    }
                    return true
                }, nil)
                for (key, value) in parts.sorted(by: { $0.0 < $1.0 }) { h.combine(key); h.combine(value) }
            }
        }
        if CGPDFDictionaryGetArray(dict, "Annots", &array), let array {
            h.combine(CGPDFArrayGetCount(array))
            for i in 0..<CGPDFArrayGetCount(array) {
                var a: CGPDFDictionaryRef?
                var rect: CGPDFArrayRef?
                if CGPDFArrayGetDictionary(array, i, &a), let a, CGPDFDictionaryGetArray(a, "Rect", &rect), let rect {
                    for k in 0..<CGPDFArrayGetCount(rect) {
                        var v: CGPDFReal = 0
                        if CGPDFArrayGetNumber(rect, k, &v) { h.combine(v) }
                    }
                }
            }
        }
        let value = h.finalize()
        return value == 0 ? 1 : value
    }

    private static func combine(_ stream: CGPDFStreamRef, into h: inout Hasher) {
        var format = CGPDFDataFormat.raw
        if let data = CGPDFStreamCopyData(stream, &format) { h.combine(data as Data) }
    }
}
