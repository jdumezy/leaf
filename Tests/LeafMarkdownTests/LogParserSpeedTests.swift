import XCTest
@testable import Leaf

/// The log parser runs on the main thread after every build: it must stay a few milliseconds
/// per few thousand lines (its patterns used to be recompiled for every line, ~130 ms a build).
final class LogParserSpeedTests: XCTestCase {
    func testParsingALongLogIsFast() {
        var lines: [String] = ["This is LuaHBTeX, Version 1.22.0 (TeX Live 2026)"]
        for i in 0..<4000 {
            switch i % 5 {
            case 0: lines.append("(./chapter\(i).tex")
            case 1: lines.append("Underfull \\hbox (badness 10000) in paragraph at lines \(i)--\(i + 2)")
            case 2:
                lines.append("Package hyperref Warning: Token not allowed in a PDF string (Unicode):")
                lines.append("(hyperref)                removing `math shift' on input line \(i).")
                lines.append("(hyperref)                ignoring it.")
            case 3: lines.append("[\(i)] some ordinary output line with words and (parentheses)")
            default: lines.append(")")
            }
        }
        lines.append("./main.tex:12: Undefined control sequence.")
        lines.append("l.12 \\foo")
        let log = lines.joined(separator: "\n")
        let root = URL(fileURLWithPath: "/tmp/project")
        _ = LogParser.parse(log: log, root: root, buildDir: root)   // warm up
        let start = CFAbsoluteTimeGetCurrent()
        let diagnostics = LogParser.parse(log: log, root: root, buildDir: root)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertTrue(diagnostics.contains { $0.severity == .warning })
        XCTAssertLessThan(elapsed, 0.010, "parsing 4000 lines took \(Int(elapsed * 1000)) ms")
        print("LogParser: 4000 lines in \(String(format: "%.1f", elapsed * 1000)) ms")
    }
}
