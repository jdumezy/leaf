import SwiftUI

/// Right-hand inspector: compile errors and warnings tied to lines, the log, and a one-click
/// "copy for agent" (paths + failing command + log).
struct IssuesView: View {
    @Bindable var model: ProjectModel
    @State private var showLog = false
    @State private var showWarnings = true

    private var items: [Diagnostic] {
        model.compiler.diagnostics.filter { showWarnings || $0.severity == .error }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(summary).font(.headline)
                Spacer()
                Toggle(isOn: $showWarnings) { Image(systemName: "exclamationmark.triangle") }
                    .toggleStyle(.button)
                    .help("Show warnings")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if items.isEmpty {
                ContentUnavailableView(model.compiler.state == .running ? "Compiling…" : "No Issues",
                                       systemImage: model.compiler.state == .running ? "hourglass" : "checkmark.circle")
            } else {
                List(items) { d in
                    Button {
                        if let file = d.file { model.reveal(file: file, line: (d.line ?? 1) - 1) }
                    } label: {
                        IssueRow(diagnostic: d, root: model.root)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }

            HStack(spacing: 8) {
                Button {
                    model.copyLogForAgent()
                } label: {
                    Label("Copy for Agent", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.glassProminent)
                .help("Copies the project path, the failing command and the full log (⌥⇧⌘C)")
                Button("Log") { showLog = true }
                    .buttonStyle(.glass)
                Spacer()
                if model.compiler.lastDuration > 0 {
                    Text(String(format: "%.1f s", model.compiler.lastDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
        .sheet(isPresented: $showLog) { LogSheet(model: model) }
    }

    private var summary: String {
        let e = model.compiler.errorCount, w = model.compiler.warningCount
        if e == 0 && w == 0 { return "Issues" }
        return [e > 0 ? "\(e) error\(e == 1 ? "" : "s")" : nil, w > 0 ? "\(w) warning\(w == 1 ? "" : "s")" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

private struct IssueRow: View {
    let diagnostic: Diagnostic
    let root: URL

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: diagnostic.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(diagnostic.severity == .error ? .red : .yellow)
            VStack(alignment: .leading, spacing: 3) {
                Text(diagnostic.message)
                    .font(.callout)
                    .lineLimit(4)
                if let file = diagnostic.file {
                    Text("\(file.path.replacingOccurrences(of: root.path + "/", with: ""))\(diagnostic.line.map { ":\($0)" } ?? "")")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if !diagnostic.context.isEmpty {
                    Text(diagnostic.context)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(3)
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

private struct LogSheet: View {
    let model: ProjectModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                Text(model.compiler.log.isEmpty ? model.compiler.toolOutput : model.compiler.log)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            HStack {
                Text(model.compiler.lastCommand)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button("Copy for Agent") { model.copyLogForAgent() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}
