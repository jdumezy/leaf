import CoreGraphics
import Foundation
import XCTest
@testable import Vellum

final class CharstringTests: XCTestCase {
    private let header = Data("""
    %!PS-AdobeFont-1.0
    /FontName /Fixture def
    /FontMatrix [0.002 0 0 0.003 4 5] def
    /FontBBox {-2 -3 90 100} def
    /Encoding StandardEncoding def
    currentfile eexec

    """.utf8)

    private func cipher() -> Data {
        var plain = Data([37, 13, 10, 0])
        func text(_ s: String) { plain.append(contentsOf: s.utf8) }
        func blob(_ prefix: String, _ bytes: [UInt8], _ end: String) {
            text("\(prefix) \(bytes.count) -| ")
            plain.append(contentsOf: bytes)
            text(" \(end)\n")
        }
        text("/lenIV -1 def\n/Subrs 10 array\n")
        blob("dup 9", [149, 6, 11], "|")
        text("/CharStrings 8 dict dup begin\n")
        blob("/A", [149, 239, 13, 139, 139, 21, 159, 6, 159, 7, 9, 14], "|-")
        blob("/acute", [142, 159, 13, 144, 6, 144, 7, 14], "|-")
        blob("/Aacute", [149, 239, 13, 142, 179, 199, 204, 247, 86, 12, 6], "|-")

        // sbw with width 200 / 2, using the long signed integer representation.
        var flex: [UInt8] = [149, 159, 255, 0, 0, 0, 200, 141, 12, 12, 139, 12, 7]
        flex += [139, 140, 12, 16]
        for (x, y) in [(5, 0), (0, 1), (5, 2), (5, 1), (5, -1), (5, -2), (5, -1)] {
            flex += [UInt8(x + 139), UInt8(y + 139), 21, 139, 141, 12, 16]
        }
        flex += [189, 179, 159, 142, 139, 12, 16, 12, 17, 12, 17, 12, 33]
        // Hint replacement returns the index of the subroutine to call.
        flex += [148, 140, 142, 12, 16, 12, 17, 10, 14]
        blob("/flex", flex, "|-")
        blob("/B", [139, 239, 13, 139, 139, 139, 205, 204, 12, 6], "|-")
        blob("/badSubr", [139, 239, 13, 147, 10, 14], "|-")
        blob("/truncated", [255, 0], "|-")
        blob("/overflow", Array(repeating: 139, count: 65) + [14], "|-")
        text("end\nmark currentfile closefile\n")
        var r: UInt16 = 55665
        return Data(plain.map {
            let b = $0 ^ UInt8(r >> 8)
            r = (r &+ UInt16(b)) &* 52845 &+ 22719
            return b
        })
    }

    func testPFAAndRaw() throws {
        let binary = cipher()
        let hex = binary.enumerated().map { i, b in
            String(format: "%02x", b) + (i % 31 == 30 ? "\r\n" : "")
        }.joined()
        let trailer = Data(("\n" + String(repeating: "0", count: 512) + "\ncleartomark\n").utf8)
        let pfa = header + Data(hex.utf8) + trailer
        let raw = header + binary + trailer
        for font in [Type1Font(data: pfa), Type1Font(data: raw), Type1Font(data: raw, clearLength: header.count)] {
            let face = try XCTUnwrap(font)
            XCTAssertEqual(face.fontName, "Fixture")
            XCTAssertEqual(face.fontBBox, CGRect(x: -2, y: -3, width: 92, height: 103))
            XCTAssertEqual(face.fontMatrix, CGAffineTransform(a: 0.002, b: 0, c: 0, d: 0.003, tx: 4, ty: 5))
            XCTAssertEqual(face.encoding[194], "acute")
            XCTAssertEqual(face.advance(forGlyph: "Aacute"), 100)
            XCTAssertEqual(face.path(forGlyph: "Aacute")?.boundingBoxOfPath, CGRect(x: 10, y: 0, width: 45, height: 65))
            XCTAssertNil(face.path(forGlyph: "B"))
            XCTAssertNil(face.path(forGlyph: "badSubr"))
            XCTAssertNil(face.path(forGlyph: "truncated"))
            XCTAssertNil(face.path(forGlyph: "overflow"))
        }
        XCTAssertNil(Type1Font(data: Data([128, 1, 255, 255, 255, 255])))
        XCTAssertNil(Type1Font(data: raw, clearLength: -1))
    }

    func testFlexAndHintReplacement() throws {
        let face = try XCTUnwrap(Type1Font(data: header + cipher(), clearLength: header.count))
        let path = try XCTUnwrap(face.path(forGlyph: "flex"))
        XCTAssertEqual(face.advance(forGlyph: "flex"), 100)
        var curves = [[CGPoint]]()
        var lines = [CGPoint]()
        var closes = 0
        path.applyWithBlock { item in
            let e = item.pointee
            switch e.type {
            case .addCurveToPoint: curves.append(Array(UnsafeBufferPointer(start: e.points, count: 3)))
            case .addLineToPoint: lines.append(e.points[0])
            case .closeSubpath: closes += 1
            default: break
            }
        }
        XCTAssertEqual(curves, [[CGPoint(x: 15, y: 21), CGPoint(x: 20, y: 23), CGPoint(x: 25, y: 24)],
                                [CGPoint(x: 30, y: 23), CGPoint(x: 35, y: 21), CGPoint(x: 40, y: 20)]])
        XCTAssertEqual(lines, [CGPoint(x: 50, y: 20)])
        XCTAssertEqual(closes, 1)
    }
}
