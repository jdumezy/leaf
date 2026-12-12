import CoreGraphics
import Foundation

/// A link annotation of a page.
public struct PageLink: @unchecked Sendable {
    public enum Target {
        /// A page of the same document (0-based) and, if known, the y of the destination's top in page space.
        case page(Int, top: CGFloat?)
        case url(URL)
    }

    public var rect: CGRect          // page user space
    public var target: Target?
    /// Border drawn by viewers (hyperref's default boxes): width in points and colour, or nil.
    var border: (width: CGFloat, color: CGColor)?

    static func links(of page: SourcePage) -> [PageLink] {
        guard let dict = page.pdf?.dictionary, let document = page.document else { return [] }
        var annots: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "Annots", &annots), let annots else { return [] }
        var result: [PageLink] = []
        for i in 0..<CGPDFArrayGetCount(annots) {
            var a: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(annots, i, &a), let a, PDFObjects.name(a, "Subtype") == "Link",
                  let rect = PDFObjects.rect(a, "Rect") else { continue }
            var link = PageLink(rect: rect, target: nil, border: nil)
            var action: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(a, "A", &action), let action {
                switch PDFObjects.name(action, "S") {
                case "URI":
                    if let s = PDFObjects.string(action, "URI"), let url = URL(string: s.trimmingCharacters(in: .whitespaces)) {
                        link.target = .url(url)
                    }
                case "GoTo":
                    link.target = destination(PDFObjects.object(action, "D"), in: document)
                default: break
                }
            } else if let dest = PDFObjects.object(a, "Dest") {
                link.target = destination(dest, in: document)
            }
            link.border = border(a)
            result.append(link)
        }
        return result
    }

    /// /Border [h v w] (default [0 0 1]) and /C colour; hyperref also writes /H and /BS.
    private static func border(_ a: CGPDFDictionaryRef) -> (CGFloat, CGColor)? {
        var width: CGFloat = 1
        var bs: CGPDFDictionaryRef?
        var array: CGPDFArrayRef?
        if CGPDFDictionaryGetDictionary(a, "BS", &bs), let bs {
            var w: CGPDFReal = 1
            if CGPDFDictionaryGetNumber(bs, "W", &w) { width = w }
        } else if CGPDFDictionaryGetArray(a, "Border", &array), let array, CGPDFArrayGetCount(array) >= 3 {
            var w: CGPDFReal = 0
            if CGPDFArrayGetNumber(array, 2, &w) { width = w }
        }
        guard width > 0 else { return nil }
        var c: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(a, "C", &c), let c else { return nil }   // no colour: not drawn
        var comps: [CGFloat] = []
        for i in 0..<CGPDFArrayGetCount(c) {
            var v: CGPDFReal = 0
            if CGPDFArrayGetNumber(c, i, &v) { comps.append(v) }
        }
        let color: CGColor
        switch comps.count {
        case 1: color = CGColor(gray: comps[0], alpha: 1)
        case 3: color = CGColor(srgbRed: comps[0], green: comps[1], blue: comps[2], alpha: 1)
        case 4: color = CGColor(genericCMYKCyan: comps[0], magenta: comps[1], yellow: comps[2], black: comps[3], alpha: 1)
        default: return nil
        }
        return (width, color)
    }

    static func drawBorders(_ links: [PageLink], in context: CGContext) {
        for link in links {
            guard let border = link.border else { continue }
            context.setStrokeColor(border.color)
            context.setLineWidth(border.width)
            context.stroke(link.rect.insetBy(dx: border.width / 2, dy: border.width / 2))
        }
    }

    // MARK: Destinations

    static func destination(_ object: CGPDFObjectRef?, in document: CGPDFDocument) -> Target? {
        guard let object else { return nil }
        var array: CGPDFArrayRef?
        var dict: CGPDFDictionaryRef?
        if CGPDFObjectGetValue(object, .array, &array), let array {
            return explicit(array, in: document)
        }
        if CGPDFObjectGetValue(object, .dictionary, &dict), let dict {
            return destination(PDFObjects.object(dict, "D"), in: document)
        }
        guard let name = PDFObjects.nameOrString(object), let resolved = named(name, in: document) else { return nil }
        return destination(resolved, in: document)
    }

    /// [page /XYZ left top zoom], [page /Fit], [page /FitH top]…
    private static func explicit(_ array: CGPDFArrayRef, in document: CGPDFDocument) -> Target? {
        guard CGPDFArrayGetCount(array) >= 1 else { return nil }
        var pageDict: CGPDFDictionaryRef?
        var index: Int?
        if CGPDFArrayGetDictionary(array, 0, &pageDict), let pageDict {
            index = pageIndex(of: pageDict, in: document)
        } else {
            var n: CGPDFInteger = 0
            if CGPDFArrayGetInteger(array, 0, &n) { index = n }   // remote-style page number
        }
        guard let index else { return nil }
        var kind: UnsafePointer<CChar>?
        var top: CGFloat?
        if CGPDFArrayGetName(array, 1, &kind), let kind {
            var v: CGPDFReal = 0
            switch String(cString: kind) {
            case "XYZ": if CGPDFArrayGetNumber(array, 3, &v) { top = v }
            case "FitH", "FitBH": if CGPDFArrayGetNumber(array, 2, &v) { top = v }
            case "FitR": if CGPDFArrayGetNumber(array, 5, &v) { top = v }
            default: break
            }
        }
        return .page(index, top: top)
    }

    private static func pageIndex(of dict: CGPDFDictionaryRef, in document: CGPDFDocument) -> Int? {
        guard document.numberOfPages > 0 else { return nil }
        for n in 1...document.numberOfPages where document.page(at: n)?.dictionary == dict { return n - 1 }
        return nil
    }

    /// Index Compare destinations once, off the main thread. A replacement can
    /// contain thousands of blue words, each with a start and end destination.
    static func comparisonAnchors(_ document: CGPDFDocument) -> [CGPDFDictionaryRef: [String: CGPoint]] {
        var names: CGPDFDictionaryRef?, dests: CGPDFDictionaryRef?
        guard let catalog = document.catalog,
              CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "Dests", &dests), let dests else { return [:] }
        var result: [CGPDFDictionaryRef: [String: CGPoint]] = [:]
        var seen = Set<CGPDFDictionaryRef>()
        func visit(_ node: CGPDFDictionaryRef, _ depth: Int) {
            guard depth < 32, seen.insert(node).inserted else { return }
            var entries: CGPDFArrayRef?, kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Names", &entries), let entries {
                for i in stride(from: 1, to: CGPDFArrayGetCount(entries), by: 2) {
                    var key: CGPDFObjectRef?, value: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(entries, i - 1, &key), let key,
                          let name = PDFObjects.nameOrString(key), name.hasPrefix("leaf."),
                          CGPDFArrayGetObject(entries, i, &value), let value,
                          let (page, point) = xyz(value) else { continue }
                    result[page, default: [:]][name] = point
                }
            }
            if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
                for i in 0..<CGPDFArrayGetCount(kids) {
                    var kid: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(kids, i, &kid), let kid { visit(kid, depth + 1) }
                }
            }
        }
        visit(dests, 0)
        return result
    }

    /// The exact location of a named XYZ destination, including its column.
    public static func position(of name: String, in document: CGPDFDocument) -> (page: Int, point: CGPoint)? {
        guard let object = named(name, in: document), let (dict, point) = xyz(object),
              let index = pageIndex(of: dict, in: document) else { return nil }
        return (index, point)
    }

    private static func xyz(_ value: CGPDFObjectRef) -> (CGPDFDictionaryRef, CGPoint)? {
        var object = value
        var dict: CGPDFDictionaryRef?
        if CGPDFObjectGetValue(object, .dictionary, &dict), let dict, let d = PDFObjects.object(dict, "D") {
            object = d
        }
        var array: CGPDFArrayRef?
        var left: CGPDFReal = 0, top: CGPDFReal = 0
        var page: CGPDFDictionaryRef?
        var kind: UnsafePointer<CChar>?
        guard CGPDFObjectGetValue(object, .array, &array), let array,
              CGPDFArrayGetDictionary(array, 0, &page), let page,
              CGPDFArrayGetName(array, 1, &kind), let kind, String(cString: kind) == "XYZ",
              CGPDFArrayGetNumber(array, 3, &top),
              CGPDFArrayGetNumber(array, 2, &left) else { return nil }
        return (page, CGPoint(x: left, y: top))
    }

    /// Named destination: the catalog's /Dests dictionary or its /Names /Dests name tree.
    private static func named(_ name: String, in document: CGPDFDocument) -> CGPDFObjectRef? {
        guard let catalog = document.catalog else { return nil }
        var dests: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "Dests", &dests), let dests, let found = PDFObjects.object(dests, name) {
            return found
        }
        var names: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "Dests", &dests), let dests else { return nil }
        return lookup(name, in: dests, depth: 0)
    }

    private static func lookup(_ name: String, in node: CGPDFDictionaryRef, depth: Int) -> CGPDFObjectRef? {
        guard depth < 32 else { return nil }
        var limits: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Limits", &limits), let limits, CGPDFArrayGetCount(limits) == 2 {
            var lo: CGPDFObjectRef?, hi: CGPDFObjectRef?
            if CGPDFArrayGetObject(limits, 0, &lo), CGPDFArrayGetObject(limits, 1, &hi),
               let l = lo.flatMap(PDFObjects.nameOrString), let h = hi.flatMap(PDFObjects.nameOrString),
               PDFObjects.compare(name, l) < 0 || PDFObjects.compare(name, h) > 0 {
                return nil
            }
        }
        var names: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Names", &names), let names {
            let count = CGPDFArrayGetCount(names)
            var i = 0
            while i + 1 < count {
                var key: CGPDFObjectRef?
                if CGPDFArrayGetObject(names, i, &key), let key, PDFObjects.nameOrString(key) == name {
                    var value: CGPDFObjectRef?
                    if CGPDFArrayGetObject(names, i + 1, &value) { return value }
                }
                i += 2
            }
        }
        var kids: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
            for i in 0..<CGPDFArrayGetCount(kids) {
                var kid: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(kids, i, &kid), let kid, let found = lookup(name, in: kid, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }
}
