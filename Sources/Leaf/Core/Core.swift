import CLeafCore
import Foundation

/// Swift wrappers around the Rust core (core/, C ABI in leaf_core.h).
enum Core {
    enum TokenKind: UInt8 {
        case text = 0, command, comment, todo, math, mathDelimiter, environmentName, brace, section, verbatim
    }

    struct Token {
        var range: NSRange
        var kind: TokenKind
    }

    struct OutlineEntry: Decodable, Hashable {
        var level: Int
        var kind: String
        var title: String
        var offset: Int
        var line: Int
    }

    static func utf16(_ s: NSString) -> [UInt16] {
        var buffer = [UInt16](repeating: 0, count: s.length)
        s.getCharacters(&buffer, range: NSRange(location: 0, length: s.length))
        return buffer
    }

    static func tokenize(_ units: [UInt16]) -> [Token] {
        var capacity = max(64, units.count / 6)
        while true {
            var out = [LeafToken](repeating: LeafToken(), count: capacity)
            let total = units.withUnsafeBufferPointer { text in
                out.withUnsafeMutableBufferPointer { o in
                    leaf_tokenize(text.baseAddress, text.count, o.baseAddress, capacity)
                }
            }
            if total <= capacity {
                return out.prefix(total).map {
                    Token(range: NSRange(location: Int($0.start), length: Int($0.len)),
                          kind: TokenKind(rawValue: $0.kind) ?? .text)
                }
            }
            capacity = total
        }
    }

    /// Tokens from `start` (0 or a checkpoint), checkpoints at least `spacing` apart, and where the
    /// scan stopped: the first checkpoint at or after `minEnd` found in `stops`, or the text length.
    /// See leaf_tokenize_from.
    static func tokenize(_ units: [UInt16], from start: Int, minEnd: Int, stops: [UInt32], spacing: Int,
                         expectedTokens: Int, expectedCheckpoints: Int) -> (tokens: [Token], checkpoints: [Int], end: Int) {
        var cap = max(64, expectedTokens)
        var markCap = max(16, expectedCheckpoints)
        while true {
            var out = [LeafToken](repeating: LeafToken(), count: cap)
            var marks = [UInt32](repeating: 0, count: markCap)
            var result = LeafTokenizeResult()
            units.withUnsafeBufferPointer { text in
                stops.withUnsafeBufferPointer { stop in
                    out.withUnsafeMutableBufferPointer { o in
                        marks.withUnsafeMutableBufferPointer { m in
                            leaf_tokenize_from(text.baseAddress, text.count, start, minEnd, stop.baseAddress, stop.count,
                                               spacing, o.baseAddress, cap, m.baseAddress, markCap, &result)
                        }
                    }
                }
            }
            if result.tokens <= cap, result.checkpoints <= markCap {
                let tokens = out.prefix(result.tokens).map {
                    Token(range: NSRange(location: Int($0.start), length: Int($0.len)), kind: TokenKind(rawValue: $0.kind) ?? .text)
                }
                return (tokens, marks.prefix(result.checkpoints).map(Int.init), result.end)
            }
            cap = max(cap, result.tokens)
            markCap = max(markCap, result.checkpoints)
        }
    }

    /// Math region around a caret, scanning from `start`: 0 or a checkpoint strictly before `offset`.
    static func mathRegion(_ units: [UInt16], from start: Int, at offset: Int) -> (range: NSRange, display: Bool)? {
        var contentStart: UInt32 = 0, length: UInt32 = 0
        var display: Int32 = 0
        let found = units.withUnsafeBufferPointer {
            leaf_math_region_from($0.baseAddress, $0.count, start, offset, &contentStart, &length, &display)
        }
        guard found != 0 else { return nil }
        return (NSRange(location: Int(contentStart), length: Int(length)), display != 0)
    }

    /// Math content range around a caret offset, and whether it is display math.
    static func mathRegion(_ units: [UInt16], at offset: Int) -> (range: NSRange, display: Bool)? {
        var start: UInt32 = 0, length: UInt32 = 0
        var display: Int32 = 0
        let found = units.withUnsafeBufferPointer {
            leaf_math_region_at($0.baseAddress, $0.count, offset, &start, &length, &display)
        }
        guard found != 0 else { return nil }
        return (NSRange(location: Int(start), length: Int(length)), display != 0)
    }

    static func outline(_ units: [UInt16]) -> [OutlineEntry] {
        guard let json = units.withUnsafeBufferPointer({ takeString(leaf_outline_json($0.baseAddress, $0.count)) })
        else { return [] }
        return (try? JSONDecoder().decode([OutlineEntry].self, from: Data(json.utf8))) ?? []
    }

    static func macros(_ units: [UInt16]) -> [String: String] {
        guard let json = units.withUnsafeBufferPointer({ takeString(leaf_macros_json($0.baseAddress, $0.count)) })
        else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
    }

    static func takeString(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { leaf_free_string(p) }
        return String(cString: p)
    }
}

struct BibResult: Decodable, Hashable, Identifiable {
    var key: String
    var title: String
    var authors: String
    var year: String
    var venue: String
    var type: String
    var file: String
    var line: Int
    var score: Double
    var id: String { key }
}

/// Thread-safe wrapper over the Rust bibliography index.
final class BibIndex: @unchecked Sendable {
    // The Rust index synchronizes itself (parsing happens outside its lock), so no lock here:
    // a search never waits for a large file being loaded.
    private let handle: OpaquePointer

    init() { handle = leaf_bib_new() }
    deinit { leaf_bib_free(handle) }

    func setFile(_ url: URL, contents: Data) {
        url.path.withCString { path in
            contents.withUnsafeBytes { bytes in
                leaf_bib_set_file(handle, path, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        }
    }

    func removeFile(_ url: URL) {
        url.path.withCString { leaf_bib_remove_file(handle, $0) }
    }

    var count: Int {
        return leaf_bib_count(handle)
    }

    func search(_ query: String, limit: Int = 30) -> [BibResult] {
        guard let json = query.withCString({ Core.takeString(leaf_bib_search_json(handle, $0, UInt32(limit))) })
        else { return [] }
        return (try? JSONDecoder().decode([BibResult].self, from: Data(json.utf8))) ?? []
    }

    func source(for key: String) -> String? {
        return key.withCString { Core.takeString(leaf_bib_entry_source(handle, $0)) }
    }
}
