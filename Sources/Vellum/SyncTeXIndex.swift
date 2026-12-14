import Foundation
import zlib

/// The sidecar belongs to the bytes being displayed. In particular, page one
/// of a cut PDF can be sheet 37 in the runner's SyncTeX stream.
public struct SyncTeXIndex: Sendable {
    public struct Sheet: Sendable {
        let files: [String]
        fileprivate let records: Data.SubSequence
        fileprivate let scale: Double
        fileprivate let offset: CGPoint

        // TeX writes end-of-word and glue positions on the baseline, in
        // scaled points from the top left. Keep box starts as weaker anchors.
        func mapped(_ text: PageText, media: CGRect) -> PageText {
            struct Mark {
                let x, y: Double
                let source: (Int, Int)
                let penalty: Double
            }
            var bands = [Int: [Mark]]()
            records.withUnsafeBytes { bytes in
                var previousY = 0
                for row in bytes.bindMemory(to: UInt8.self).split(separator: 10) {
                    guard let kind = row.first, [120, 103, 107, 40, 104, 36].contains(kind) else { continue }
                    var i = row.startIndex + 1
                    func number() -> Int? {
                        let negative = i < row.endIndex && row[i] == 45
                        if negative { i += 1 }
                        let start = i
                        var n = 0
                        while i < row.endIndex, (48...57).contains(row[i]) {
                            guard n <= 1_000_000_000 else { return nil }
                            n = n * 10 + Int(row[i] - 48)
                            i += 1
                        }
                        return start == i ? nil : (negative ? -n : n)
                    }
                    func take(_ byte: UInt8) -> Bool {
                        guard i < row.endIndex, row[i] == byte else { return false }
                        i += 1
                        return true
                    }
                    guard let file = number(), take(44), let line = number() else { continue }
                    if take(44) { _ = number() }
                    guard take(58), let h = number(), take(44) else { continue }
                    if !take(61) {
                        guard let v = number() else { continue }
                        previousY = v
                    }
                    guard line > 0, files.indices.contains(file), !files[file].isEmpty else { continue }
                    let y = media.maxY - Double(previousY) * scale - offset.y
                    let x = media.minX + Double(h) * scale + offset.x
                    guard media.insetBy(dx: -50, dy: -50).contains(CGPoint(x: x, y: y)) else { continue }
                    let mark = Mark(x: x, y: y, source: (file, line), penalty: kind == 120 || kind == 103 ? 0 : 6)
                    bands[Int(y / 12), default: []].append(mark)
                }
            }
            var glyphs = text.glyphs
            for line in text.lines {
                var i = line.range.lowerBound
                while i < line.range.upperBound {
                    let range = text.wordRange(around: i).clamped(to: line.range)
                    let r = glyphs[range].reduce(CGRect.null) { $0.union($1.rect) }
                    i = max(i + 1, range.upperBound)
                    guard !r.isNull, r.midY.isFinite, abs(r.midY) < 1e7 else { continue }
                    let band = Int(r.midY / 12)
                    var score = Double.infinity, best: Mark?
                    for b in (band - 1)...(band + 1) {
                        for mark in bands[b] ?? [] {
                            let dy = abs(mark.y - (r.minY + r.height * 0.2))
                            let dx = max(0, r.minX - mark.x, mark.x - r.maxX)
                            guard dy <= max(6, r.height * 0.7), dx <= 32 else { continue }
                            let cost = dy * 4 + dx + mark.penalty + abs(mark.x - r.maxX) * 0.04
                            if cost < score { score = cost; best = mark }
                        }
                    }
                    if let best { for k in range { glyphs[k].source = best.source } }
                }
            }
            return PageText(glyphs: glyphs)
        }
    }

    public let sheets: [Int: Sheet]

    public static func read(_ url: URL) -> Data? {
        guard url.pathExtension == "gz" else { return try? Data(contentsOf: url) }
        guard let file = gzopen(url.path, "rb") else { return nil }
        defer { gzclose(file) }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while result.count < 256 << 20 {
            let count = gzread(file, &buffer, 65536)
            if count == 0 { return result }
            guard count > 0 else { return nil }
            result.append(buffer, count: Int(count))
        }
        return nil
    }

    /// Only scan sheet boundaries and file names up front. Parse positions
    /// lazily when the viewer first needs this particular page's text.
    public init?(_ data: Data, main: URL, root: URL? = nil, stage: URL? = nil, cutPage: Int? = nil) {
        guard data.starts(with: "SyncTeX Version:".utf8) else { return nil }
        var files = [String](), ranges = [Int: Range<Int>]()
        var unit = 1.0, mag = 1000.0, offset = CGPoint.zero
        var sheet: (Int, Int)?, complete = false
        let prefix = stage.map { $0.standardizedFileURL.path + "/" }
        data.withUnsafeBytes { bytes in
            let bytes = bytes.bindMemory(to: UInt8.self)
            var lo = 0
            while lo < bytes.count {
                let hi = bytes[lo...].firstIndex(of: 10) ?? bytes.count
                defer { lo = hi + 1 }
                guard [73, 123, 125, 77, 85, 88, 89, 80].contains(bytes[lo]) else { continue }
                let row = String(decoding: bytes[lo..<hi], as: UTF8.self)
                if row.hasPrefix("Input:") {
                    let parts = row.split(separator: ":", maxSplits: 2)
                    guard parts.count == 3, let id = Int(parts[1]), (1...65535).contains(id) else { continue }
                    var url = URL(fileURLWithPath: String(parts[2]), relativeTo: main.deletingLastPathComponent()).standardizedFileURL
                    if let root, let prefix, url.path.hasPrefix(prefix) {
                        url = root.appendingPathComponent(String(url.path.dropFirst(prefix.count)))
                    }
                    if files.count <= id { files += repeatElement("", count: id + 1 - files.count) }
                    files[id] = url.path
                } else if row.first == "{", let n = Int(row.dropFirst()) {
                    sheet = (n, hi + 1)
                } else if row.first == "}", let (n, start) = sheet, Int(row.dropFirst()) == n {
                    ranges[n] = (data.startIndex + start)..<(data.startIndex + lo)
                    sheet = nil
                } else if row == "Postamble:" {
                    // A finisher calls tex.finish inside stop_page_number,
                    // after all nodes but before the matching sheet trailer.
                    if let (n, start) = sheet, cutPage == n {
                        ranges[n] = (data.startIndex + start)..<(data.startIndex + lo)
                        sheet = nil
                    }
                    complete = true
                } else if let value = Double(row.split(separator: ":").last ?? ""), value.isFinite {
                    if row.hasPrefix("Unit:") { unit = value }
                    if row.hasPrefix("Magnification:") { mag = value }
                    if row.hasPrefix("X Offset:") { offset.x = value / 65781.76 }
                    if row.hasPrefix("Y Offset:") { offset.y = value / 65781.76 }
                }
            }
        }
        guard complete, sheet == nil, !ranges.isEmpty, !files.isEmpty, mag > 0, unit > 0 else { return nil }
        let scale = unit * mag / (1000 * 65781.76)
        if let cutPage {
            guard let range = ranges[cutPage] else { return nil }
            // Do not retain all earlier sheets for each individual patch.
            sheets = [cutPage: Sheet(files: files, records: data.subdata(in: range), scale: scale, offset: offset)]
        } else {
            sheets = ranges.mapValues { Sheet(files: files, records: data[$0], scale: scale, offset: offset) }
        }
    }
}
