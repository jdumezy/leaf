import AppKit
import SwiftUI

/// Completion for `\commands`, `\begin{environments}` and `\ref{labels}`: a built-in vocabulary
/// plus everything the project defines or uses, filtered in memory on every keystroke.
struct CompletionItem: Hashable {
    enum Kind { case command, environment, label }
    let kind: Kind
    let name: String
    /// Mandatory arguments inserted as `{}` (commands only).
    var arguments = 0
    var detail = ""
}

@Observable
final class CommandCompletionModel {
    var items: [CompletionItem] = []
    var selection = 0
    var query = ""
    var kind: CompletionItem.Kind = .command
}

/// What the project defines and uses, rescanned at most every few seconds.
final class ProjectVocabulary {
    private(set) var commands: [String: (count: Int, arguments: Int, defined: Bool)] = [:]
    private(set) var environments: [String: Int] = [:]
    private(set) var labels: [(name: String, detail: String)] = []
    private var scannedAt = Date.distantPast
    private var scanning = false

    private static let command = try! NSRegularExpression(pattern: #"\\([A-Za-z]+)"#)
    private static let definition = try! NSRegularExpression(pattern:
        #"\\(?:(?:re|provide)?newcommand\*?|DeclareMathOperator\*?|(?:New|Renew|Provide|Declare)DocumentCommand)\s*\{?\s*\\([A-Za-z]+)\s*\}?\s*(?:\[(\d)\])?|\\def\\([A-Za-z]+)"#)
    private static let environment = try! NSRegularExpression(pattern:
        #"\\(?:begin|newenvironment|renewenvironment|newtheorem\*?)\s*\{([A-Za-z*]+)\}"#)
    private static let label = try! NSRegularExpression(pattern: #"\\label\s*\{([^}\s]+)\}"#)

    /// Rescans in the background when older than a few seconds; results arrive for the next keystroke.
    func refresh(project: ProjectModel, force: Bool = false) {
        guard !scanning, force || Date().timeIntervalSince(scannedAt) > 3 else { return }
        scanning = true
        let root = project.root
        let files = Self.texFiles(project.tree)
        let texts = files.map { ($0, project.text(of: $0) ?? "") }
        DispatchQueue.global(qos: .userInitiated).async {
            var commands: [String: (count: Int, arguments: Int, defined: Bool)] = [:]
            var environments: [String: Int] = [:]
            var labels: [(String, String)] = []
            for (url, text) in texts {
                let ns = text as NSString
                let all = NSRange(location: 0, length: ns.length)
                for m in Self.command.matches(in: text, range: all) {
                    let name = ns.substring(with: m.range(at: 1))
                    commands[name, default: (0, 0, false)].count += 1
                }
                for m in Self.definition.matches(in: text, range: all) {
                    let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 3)
                    guard r.location != NSNotFound else { continue }
                    let name = ns.substring(with: r)
                    let args = m.range(at: 2).location != NSNotFound ? Int(ns.substring(with: m.range(at: 2))) ?? 0 : 0
                    var entry = commands[name, default: (0, 0, false)]
                    entry.arguments = args
                    entry.defined = true
                    commands[name] = entry
                }
                for m in Self.environment.matches(in: text, range: all) {
                    environments[ns.substring(with: m.range(at: 1)), default: 0] += 1
                }
                let relative = url.path.hasPrefix(root.path + "/") ? String(url.path.dropFirst(root.path.count + 1)) : url.lastPathComponent
                for m in Self.label.matches(in: text, range: all) {
                    let line = ns.substring(to: m.range.location).reduce(into: 1) { n, c in if c == "\n" { n += 1 } }
                    labels.append((ns.substring(with: m.range(at: 1)), "\(relative):\(line)"))
                }
            }
            DispatchQueue.main.async {
                self.commands = commands
                self.environments = environments
                self.labels = labels
                self.scannedAt = Date()
                self.scanning = false
            }
        }
    }

    private static func texFiles(_ node: FileNode) -> [URL] {
        if node.isDirectory { return (node.children ?? []).flatMap(texFiles) }
        return ["tex", "sty", "cls", "ltx"].contains(node.url.pathExtension.lowercased()) ? [node.url] : []
    }
}

final class CommandCompletion {
    let model = CommandCompletionModel()
    private let panel: NSPanel
    private weak var textView: LeafTextView?
    private weak var project: ProjectModel?
    private let vocabulary = ProjectVocabulary()
    private var partialRange = NSRange(location: NSNotFound, length: 0)
    private var isBegin = false
    /// Set while inserting an accepted item, so that edit does not reopen the list.
    private var inserting = false
    private(set) var isVisible = false

    init(textView: LeafTextView, project: ProjectModel) {
        self.textView = textView
        self.project = project
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 200),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: CommandList(model: model) { [weak self] index in
            self?.model.selection = index
            self?.accept()
        })
        host.sizingOptions = []
        panel.contentView = host
        vocabulary.refresh(project: project, force: true)
    }

    // MARK: Context

    private static let environmentContext = /\\(begin|end)\s*\{([A-Za-z*]*)$/
    private static let labelContext = /\\(?:[A-Za-z]*ref|eqref|autoref|[cC]ref|pageref|vref|nameref)\*?\{([^}]*)$/
    private static let commandContext = /(?:^|[^\\])\\([A-Za-z]+)$/

    /// Call after each edit; `typed` is false for caret moves (they only close the list).
    func update(typed: Bool) {
        guard !inserting, let textView, let project, textView.selectedRange().length == 0 else { hide(); return }
        let ns = textView.string as NSString
        let caret = textView.selectedRange().location
        let lineStart = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        let before = ns.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        if Self.inComment(before) { hide(); return }

        var kind: CompletionItem.Kind
        var partial: String
        if let m = before.firstMatch(of: Self.environmentContext) {
            kind = .environment
            partial = String(m.2)
            isBegin = m.1 == "begin"
        } else if let m = before.firstMatch(of: Self.labelContext) {
            kind = .label
            partial = String(String(m.1).split(separator: ",", omittingEmptySubsequences: false).last ?? "")
                .trimmingCharacters(in: .whitespaces)
        } else if let m = before.firstMatch(of: Self.commandContext) {
            kind = .command
            partial = String(m.1)
        } else {
            hide(); return
        }
        // Only typing opens the list; moving the caret just keeps an open one in step.
        guard typed || isVisible else { return }
        vocabulary.refresh(project: project)
        let length = (partial as NSString).length
        partialRange = NSRange(location: caret - length, length: length)
        let items = candidates(kind: kind, query: partial)
        // A finished word with nothing more to offer closes the list (Return then types a newline).
        if items.isEmpty || (items.count == 1 && items[0].name == partial && items[0].arguments == 0 && kind == .command) {
            hide(); return
        }
        if partial != model.query || kind != model.kind || !isVisible { model.selection = 0 }
        model.query = partial
        model.kind = kind
        model.items = items
        model.selection = min(model.selection, items.count - 1)
        show()
    }

    private static func inComment(_ before: String) -> Bool {
        var escaped = false
        for c in before {
            if c == "%" && !escaped { return true }
            escaped = c == "\\" ? !escaped : false
        }
        return false
    }

    private func candidates(kind: CompletionItem.Kind, query: String) -> [CompletionItem] {
        var pool: [(item: CompletionItem, weight: Int)] = []
        switch kind {
        case .command:
            var seen = Set<String>()
            for (name, entry) in vocabulary.commands where entry.defined || entry.count > 1 {
                let builtin = LatexVocabulary.commandArguments[name]
                pool.append((CompletionItem(kind: .command, name: name,
                                            arguments: entry.defined ? entry.arguments : (builtin ?? 0),
                                            detail: entry.defined ? "defined here" : ""),
                             entry.count + (entry.defined ? 1000 : 0)))
                seen.insert(name)
            }
            for (i, (name, args)) in LatexVocabulary.commands.enumerated() where !seen.contains(name) {
                pool.append((CompletionItem(kind: .command, name: name, arguments: args), -i))
            }
        case .environment:
            var seen = Set<String>()
            for (name, count) in vocabulary.environments where name != "document" || count == 0 {
                pool.append((CompletionItem(kind: .environment, name: name), count))
                seen.insert(name)
            }
            for (i, name) in LatexVocabulary.environments.enumerated() where !seen.contains(name) {
                pool.append((CompletionItem(kind: .environment, name: name), -i))
            }
        case .label:
            for label in vocabulary.labels {
                pool.append((CompletionItem(kind: .label, name: label.name, detail: label.detail), 0))
            }
        }
        let lower = query.lowercased()
        var scored: [(CompletionItem, Int, Int)] = []
        for (item, weight) in pool {
            let match: Int
            if query.isEmpty { match = 1 }
            else if item.name.hasPrefix(query) { match = 4 }
            else if item.name.lowercased().hasPrefix(lower) { match = 3 }
            else if item.name.lowercased().contains(lower) { match = 2 }
            else if Self.isSubsequence(lower, of: item.name.lowercased()) { match = 1 }
            else { continue }
            scored.append((item, match, weight))
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.2 != b.2 { return a.2 > b.2 }
            return a.0.name.count < b.0.name.count
        }
        return scored.prefix(40).map(\.0)
    }

    private static func isSubsequence(_ needle: String, of hay: String) -> Bool {
        var it = hay.makeIterator()
        outer: for c in needle {
            while let h = it.next() { if h == c { continue outer } }
            return false
        }
        return true
    }

    // MARK: Keys

    func handle(_ event: NSEvent) -> Bool {
        guard isVisible else { return false }
        switch event.keyCode {
        case 125: model.selection = min(model.selection + 1, model.items.count - 1); return true
        case 126: model.selection = max(model.selection - 1, 0); return true
        case 36, 76, 48: accept(); return true
        case 53: hide(); return true
        default: return false
        }
    }

    // MARK: Accept

    private func accept() {
        guard let textView, model.items.indices.contains(model.selection) else { hide(); return }
        let item = model.items[model.selection]
        let ns = textView.string as NSString
        let range = partialRange
        guard range.location != NSNotFound, NSMaxRange(range) <= ns.length else { hide(); return }
        let after = NSMaxRange(range) < ns.length ? ns.substring(with: NSRange(location: NSMaxRange(range), length: 1)) : ""
        var text = item.name
        var replace = range
        var caretOffset: Int
        switch item.kind {
        case .command:
            if item.arguments > 0 && after != "{" {
                text += String(repeating: "{}", count: item.arguments)
                caretOffset = (item.name as NSString).length + 1
            } else {
                caretOffset = (item.name as NSString).length
            }
        case .label:
            caretOffset = (text as NSString).length
            if after != "}" { text += "}"; caretOffset += 1 } else { caretOffset += 1 }
        case .environment:
            if after == "}" { replace.length += 1 }
            text += "}"
            caretOffset = (text as NSString).length
            if isBegin, !hasMatchingEnd(item.name, after: NSMaxRange(range), in: ns) {
                let lineStart = ns.lineRange(for: NSRange(location: range.location, length: 0)).location
                let line = ns.substring(with: NSRange(location: lineStart, length: range.location - lineStart))
                let indent = String(line.prefix { $0 == " " || $0 == "\t" })
                let inner = "\n" + indent + "  "
                text += inner + "\n" + indent + "\\end{\(item.name)}"
                caretOffset += (inner as NSString).length
            }
        }
        hide()
        inserting = true
        defer { inserting = false }
        if textView.shouldChangeText(in: replace, replacementString: text) {
            textView.textStorage?.replaceCharacters(in: replace, with: text)
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: replace.location + caretOffset, length: 0))
        }
    }

    /// An `\end{name}` already follows before any other `\begin{name}` (don't add a second one).
    private func hasMatchingEnd(_ name: String, after location: Int, in ns: NSString) -> Bool {
        let rest = ns.substring(from: location) as NSString
        let end = rest.range(of: "\\end{\(name)}")
        guard end.location != NSNotFound else { return false }
        let nextBegin = rest.range(of: "\\begin{\(name)}")
        return nextBegin.location == NSNotFound || nextBegin.location > end.location
    }

    // MARK: Panel

    private func show() {
        guard let textView, let window = textView.window else { return }
        let caretRect = textView.firstRect(forCharacterRange: NSRange(location: partialRange.location, length: 0),
                                           actualRange: nil)
        let rows = CGFloat(min(model.items.count, 9))
        let size = NSSize(width: 340, height: rows * 26 + 12)
        var origin = NSPoint(x: caretRect.minX - 12, y: caretRect.minY - size.height - 4)
        if let screen = window.screen?.visibleFrame {
            if origin.y < screen.minY { origin.y = caretRect.maxY + 4 }
            origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if !isVisible {
            isVisible = true
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}

// MARK: - UI

private struct CommandList: View {
    @Bindable var model: CommandCompletionModel
    var onPick: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(model.items.enumerated()), id: \.offset) { index, item in
                        CommandRow(item: item, selected: index == model.selection)
                            .id("\(model.query)|\(index)")
                            .contentShape(Rectangle())
                            .onTapGesture { onPick(index) }
                    }
                }
                .padding(6)
            }
            .scrollIndicators(.never)
            .onChange(of: model.selection) { _, s in proxy.scrollTo("\(model.query)|\(s)") }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }
}

private struct CommandRow: View {
    let item: CompletionItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(badge)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 26, height: 16)
                .background(badgeColor, in: .rect(cornerRadius: 4))
            Text(display)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(item.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 7))
    }

    private var display: String {
        switch item.kind {
        case .command: "\\" + item.name + String(repeating: "{}", count: item.arguments)
        case .environment, .label: item.name
        }
    }
    private var badge: String {
        switch item.kind { case .command: "cmd"; case .environment: "env"; case .label: "ref" }
    }
    private var badgeColor: Color {
        switch item.kind { case .command: .blue; case .environment: .teal; case .label: .orange }
    }
}
