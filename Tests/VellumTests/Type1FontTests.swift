import XCTest
import CoreGraphics
import Foundation
@testable import Vellum

final class Type1FontTests: XCTestCase {
    private func texFile(_ name: String) throws -> URL {
        guard let path = TeX.find(name) else { throw XCTSkip("missing " + name) }
        return URL(fileURLWithPath: path)
    }

    private func font(_ name: String) throws -> Type1Font {
        let data = try Data(contentsOf: texFile(name + ".pfb"))
        return try XCTUnwrap(Type1Font(data: data))
    }

    private func checkAFM(_ name: String) throws {
        let face = try font(name)
        let afm = try String(contentsOf: texFile(name + ".afm"), encoding: .isoLatin1)
        var widths = 0, boxes = 0
        var failures = [String]()
        for line in afm.components(separatedBy: .newlines) where line.hasPrefix("C ") {
            let fields = line.split(separator: ";").map { $0.split(whereSeparator: { $0.isWhitespace }) }
            func field(_ key: Substring) -> [Substring] {
                Array((fields.first { $0.first == key } ?? []).dropFirst())
            }
            let glyph = String(try XCTUnwrap(field("N").first))
            let wx = CGFloat(try XCTUnwrap(field("WX").first.flatMap { Double($0) }))
            let bounds = field("B").compactMap { Double($0) }.map { CGFloat($0) }
            XCTAssertEqual(bounds.count, 4)
            widths += 1
            let advance = face.advance(forGlyph: glyph)
            if !(advance.map { abs($0 - wx) <= 0.5 } ?? false) {
                failures.append("\(glyph) width expected \(wx), got \(String(describing: advance))")
            }
            guard bounds.count == 4, bounds[2] > bounds[0], bounds[3] > bounds[1] else { continue }
            boxes += 1
            let box = face.path(forGlyph: glyph)?.boundingBoxOfPath ?? .null
            let actual = [box.minX, box.minY, box.maxX, box.maxY]
            if box.isNull || !zip(actual, bounds).allSatisfy({ abs($0 - $1) <= 1.5 }) {
                failures.append("\(glyph) box expected \(bounds), got \(box)")
            }
        }
        print("\(name): \(widths) advances, \(boxes) boxes, \(failures.count) failures")
        XCTAssertGreaterThan(widths, 0)
        XCTAssertGreaterThan(boxes, 0)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testCMRMetrics() throws { try checkAFM("cmr10") }
    func testCMMIMetrics() throws { try checkAFM("cmmi10") }
    func testCMSYMetrics() throws { try checkAFM("cmsy10") }
    func testCMEXMetrics() throws { try checkAFM("cmex10") }
    func testMSAMMetrics() throws { try checkAFM("msam10") }

    func testEncoding() throws {
        let roman = try font("cmr10")
        XCTAssertEqual(roman.encoding.count, 256)
        XCTAssertEqual(roman.encoding[12], "fi")
        XCTAssertEqual(roman.encoding[65], "A")
        XCTAssertEqual(try font("cmmi10").encoding[11], "alpha")
        XCTAssertTrue(try XCTUnwrap(roman.path(forCode: 12)) === roman.path(forGlyph: "fi"))
    }

    private func checkInk(_ face: Type1Font, _ name: String) throws {
        let path = try XCTUnwrap(face.path(forGlyph: name))
        let box = path.boundingBoxOfPath
        let scale: CGFloat = 0.05
        let width = Int(ceil(box.width * scale)) + 4
        let height = Int(ceil(box.height * scale)) + 4
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 2 - box.minX * scale, y: 2 - box.minY * scale)
        context.scaleBy(x: scale, y: scale)
        context.addPath(path)
        context.setFillColor(gray: 1, alpha: 1)
        context.fillPath(using: .winding)
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let ink = (0..<(width * height)).filter { data[$0] >= 128 }.count
        let fraction = Double(ink) / Double(width * height)
        XCTAssertTrue((0.05...0.85).contains(fraction), "\(name) ink coverage \(fraction)")
    }

    func testRasterization() throws {
        let roman = try font("cmr10")
        try checkInk(roman, "a")
        try checkInk(roman, "fi")
        try checkInk(font("cmmi10"), "alpha")
    }

    func testTiming() throws {
        let data = try Data(contentsOf: texFile("cmr10.pfb"))
        var parses = [Double](), paths = [Double]()
        for _ in 0..<11 {
            let start = DispatchTime.now().uptimeNanoseconds
            let face = try XCTUnwrap(Type1Font(data: data))
            parses.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            for name in face.glyphNames {
                let t = DispatchTime.now().uptimeNanoseconds
                let path = face.path(forGlyph: name)
                paths.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e3)
                XCTAssertNotNil(path)
            }
        }
        print(String(format: "cmr10 median parse %.3f ms, median first path %.2f µs",
                     parses.sorted()[parses.count / 2], paths.sorted()[paths.count / 2]))
    }

    func testEmbeddedFonts() throws {
        let pdf = try XCTUnwrap(CGPDFDocument(Fixtures.url(Fixtures.article) as CFURL))
        let page = try XCTUnwrap(pdf.page(at: 1))
        var node = try XCTUnwrap(page.dictionary)
        func dict(_ d: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
            var result: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(d, key, &result)
            return result
        }
        var resources = dict(node, "Resources")
        while resources == nil, let parent = dict(node, "Parent") {
            node = parent
            resources = dict(node, "Resources")
        }
        let fonts = try XCTUnwrap(dict(try XCTUnwrap(resources), "Font"))
        var keys = [String]()
        withUnsafeMutablePointer(to: &keys) { pointer in
            CGPDFDictionaryApplyFunction(fonts, { key, _, info in
                info!.assumingMemoryBound(to: [String].self).pointee.append(String(cString: key))
            }, pointer)
        }
        var faces = 0, checked = 0
        for key in keys.sorted() {
            let dictionary = try XCTUnwrap(dict(fonts, key))
            guard let descriptor = dict(dictionary, "FontDescriptor") else { continue }
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(descriptor, "FontFile", &stream), let stream else { continue }
            let streamDict = try XCTUnwrap(CGPDFStreamGetDictionary(stream))
            var length = 0
            XCTAssertTrue(CGPDFDictionaryGetInteger(streamDict, "Length1", &length))
            var format = CGPDFDataFormat.raw
            let bytes = try XCTUnwrap(CGPDFStreamCopyData(stream, &format)) as Data
            let face = try XCTUnwrap(Type1Font(data: bytes, clearLength: length), key)
            faces += 1
            let embeddedNames = Set(face.glyphNames)
            XCTAssertTrue(embeddedNames.contains { face.path(forGlyph: $0)?.isEmpty == false }, key)
            var names = face.encoding
            var differences: CGPDFArrayRef?
            if let encoding = dict(dictionary, "Encoding"),
               CGPDFDictionaryGetArray(encoding, "Differences", &differences), let differences {
                var code = 0
                for i in 0..<CGPDFArrayGetCount(differences) {
                    var n = 0
                    var glyph: UnsafePointer<CChar>?
                    if CGPDFArrayGetInteger(differences, i, &n) { code = n }
                    else if CGPDFArrayGetName(differences, i, &glyph), let glyph, names.indices.contains(code) {
                        names[code] = String(cString: glyph)
                        code += 1
                    }
                }
            }
            var widthsRef: CGPDFArrayRef?
            XCTAssertTrue(CGPDFDictionaryGetArray(dictionary, "Widths", &widthsRef))
            let widths = try XCTUnwrap(widthsRef)
            var first = 0
            XCTAssertTrue(CGPDFDictionaryGetInteger(dictionary, "FirstChar", &first))
            var count = 0
            for i in 0..<CGPDFArrayGetCount(widths) {
                let code = first + i
                var w: CGPDFReal = 0
                XCTAssertTrue(CGPDFArrayGetNumber(widths, i, &w))
                guard names.indices.contains(code), let name = names[code], embeddedNames.contains(name) else {
                    continue   // not in the subset (pdfTeX still writes a width for it)
                }
                let advance = try XCTUnwrap(face.advance(forGlyph: name), "\(key) /\(name)")
                XCTAssertEqual(advance, CGFloat(w), accuracy: 1.0, "\(key) code \(code) /\(name)")
                count += 1
            }
            XCTAssertGreaterThan(count, 0, key)
            checked += count
        }
        XCTAssertGreaterThan(faces, 0)
        print("PDF page 1: \(faces) embedded Type 1 fonts, \(checked) widths")
        withExtendedLifetime(pdf) {}
    }
}
