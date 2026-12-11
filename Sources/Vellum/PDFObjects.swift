import CoreGraphics
import Foundation

/// Small helpers over CGPDF objects.
enum PDFObjects {
    static func name(_ dict: CGPDFDictionaryRef, _ key: String) -> String? {
        var n: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, key, &n), let n else { return nil }
        return String(cString: n)
    }

    static func string(_ dict: CGPDFDictionaryRef, _ key: String) -> String? {
        var s: CGPDFStringRef?
        guard CGPDFDictionaryGetString(dict, key, &s), let s else { return nil }
        return latin1(s)
    }

    /// A PDF string's bytes as text (URIs are 7-bit ASCII; hyperref names too).
    static func latin1(_ s: CGPDFStringRef) -> String {
        if let text = CGPDFStringCopyTextString(s) as String? { return text }
        guard let p = CGPDFStringGetBytePtr(s) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: CGPDFStringGetLength(s)), as: UTF8.self)
    }

    static func object(_ dict: CGPDFDictionaryRef, _ key: String) -> CGPDFObjectRef? {
        var o: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dict, key, &o) ? o : nil
    }

    static func nameOrString(_ object: CGPDFObjectRef) -> String? {
        var n: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(object, .name, &n), let n { return String(cString: n) }
        var s: CGPDFStringRef?
        if CGPDFObjectGetValue(object, .string, &s), let s {
            guard let p = CGPDFStringGetBytePtr(s) else { return "" }
            return String(decoding: UnsafeBufferPointer(start: p, count: CGPDFStringGetLength(s)), as: UTF8.self)
        }
        return nil
    }

    /// Byte-wise comparison, as name trees are sorted.
    static func compare(_ a: String, _ b: String) -> Int {
        let x = Array(a.utf8), y = Array(b.utf8)
        for (p, q) in zip(x, y) where p != q { return p < q ? -1 : 1 }
        return x.count == y.count ? 0 : (x.count < y.count ? -1 : 1)
    }

    static func rect(_ dict: CGPDFDictionaryRef, _ key: String) -> CGRect? {
        var a: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, key, &a), let a, let v = numbers(a), v.count == 4 else { return nil }
        return CGRect(x: min(v[0], v[2]), y: min(v[1], v[3]), width: abs(v[2] - v[0]), height: abs(v[3] - v[1]))
    }

    static func numbers(_ a: CGPDFArrayRef) -> [CGFloat]? {
        var out: [CGFloat] = []
        for i in 0..<CGPDFArrayGetCount(a) {
            var v: CGPDFReal = 0
            guard CGPDFArrayGetNumber(a, i, &v) else { return nil }
            out.append(v)
        }
        return out
    }

    static func number(_ dict: CGPDFDictionaryRef, _ key: String) -> CGFloat? {
        var v: CGPDFReal = 0
        return CGPDFDictionaryGetNumber(dict, key, &v) ? v : nil
    }

    static func data(_ stream: CGPDFStreamRef) -> Data? {
        var format = CGPDFDataFormat.raw
        guard let d = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw else { return nil }
        return d
    }

    static func matrix(_ dict: CGPDFDictionaryRef, _ key: String) -> CGAffineTransform? {
        var a: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, key, &a), let a, let v = numbers(a), v.count == 6 else { return nil }
        return CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
    }
}
