import AppKit
import LeafTools
import SwiftUI
import UniformTypeIdentifiers

/// Runs an export: plan and write the files, build them once (optional), zip.
@Observable
final class SubmissionExporter {
    enum Phase: Equatable {
        case options
        case working(String)
        /// The export does not build: the first error, with the zip not written yet.
        case checkFailed(message: String, location: String?, detail: String?)
        case done(zip: URL, files: Int, bytes: Int, checked: Bool)
        case failed(String)
    }

    private(set) var phase: Phase = .options
    private(set) var missing: [String] = []
    private(set) var notes: [String] = []

    @ObservationIgnored private var process: GuardedProcess?
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private var exportFolder: URL?
    @ObservationIgnored private var destination: URL?
    @ObservationIgnored private var fileCount = 0
    private static let queue = DispatchQueue(label: "leaf.export", qos: .userInitiated)

    /// The compile check's limits: as for any build, a runaway one cannot take the Mac down.
    static let limits = GuardedProcess.Limits(maxProcesses: 64, maxMemoryBytes: 4 << 30, timeout: 300)

    func start(project: ProjectModel, options: SubmissionExport.Options, check: Bool, destination: URL) {
        guard let main = project.mainFile?.standardizedFileURL else {
            phase = .failed("This project has no main file (a .tex file with \\documentclass).")
            return
        }
        cancelled = false
        self.destination = destination
        phase = .working("Collecting files…")
        // Unsaved edits are exported as they are on screen.
        var open: [URL: String] = [:]
        for url in project.openTabs { if let text = project.text(of: url) { open[url.standardizedFileURL] = text } }
        let buildDirectory = project.compiler.buildDirectory
        let job = main.deletingPathExtension().lastPathComponent
        let bbl = buildDirectory.appendingPathComponent(job + ".bbl")
        let fls = buildDirectory.appendingPathComponent(job + ".fls")
        var engine = project.compiler.engineFlags(for: main)
        if engine.isEmpty {   // the project's latexmkrc chooses: read its choice
            let rc = ["latexmkrc", ".latexmkrc"].map { main.deletingLastPathComponent().appendingPathComponent($0) }
                .compactMap { try? String(contentsOf: $0, encoding: .utf8) }.first ?? ""
            engine = SubmissionExport.engineFlags(latexmkrc: rc)
        }
        let latexmk = Toolchain.which("latexmk")?.path ?? "/Library/TeX/texbin/latexmk"
        let environment = Toolchain.environment
        let root = project.root
        let folderName = root.lastPathComponent + "-submission"

        Self.queue.async { [weak self] in
            guard let self else { return }
            let plan = SubmissionExport.plan(main: main, root: root, options: options,
                                             fls: FileManager.default.fileExists(atPath: fls.path) ? fls : nil,
                                             bbl: FileManager.default.fileExists(atPath: bbl.path) ? bbl : nil) {
                open[$0.standardizedFileURL] ?? TeXFlattener.readFile($0)
            }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("leaf-export-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent(folderName, isDirectory: true)
            do {
                try SubmissionExport.write(plan, to: folder)
            } catch {
                self.finish(.failed("Could not write the files: \(error.localizedDescription)"))
                return
            }
            DispatchQueue.main.async {
                self.exportFolder = folder
                self.fileCount = plan.paths.count
                self.missing = plan.missing
                self.notes = plan.notes
            }
            guard check else { self.zip(folder, checked: false); return }
            DispatchQueue.main.async { if !self.cancelled { self.phase = .working("Checking that it compiles…") } }
            do {
                let result = try SubmissionExport.check(folder: folder, mainName: plan.mainName, engineFlags: engine,
                                                        runBibliography: plan.bbl == nil, latexmk: latexmk,
                                                        environment: environment, limits: Self.limits) { runner in
                    DispatchQueue.main.sync { self.process = runner }
                    if self.cancelled { runner.cancel() }
                }
                defer { try? FileManager.default.removeItem(at: result.folder) }
                if self.cancelled { return }
                if result.outcome.succeeded, result.pdf != nil {
                    self.zip(folder, checked: true)
                } else {
                    self.finish(Self.failure(result, mainName: plan.mainName))
                }
            } catch {
                self.finish(.failed("Could not build the export: \(error.localizedDescription)"))
            }
        }
    }

    /// The first error of a failed check, as file:line and message.
    private static func failure(_ result: SubmissionExport.CheckResult, mainName: String) -> Phase {
        let log = (try? String(contentsOf: result.log, encoding: .utf8))
            ?? (try? String(contentsOf: result.log, encoding: .isoLatin1)) ?? ""
        let first = LogParser.parse(log: log, root: result.folder, buildDir: result.folder)
            .first { $0.severity == .error }
        if let stop = result.outcome.stopReason {
            return .checkFailed(message: stop, location: nil, detail: nil)
        }
        if let first {
            var location: String?
            if let file = first.file {
                let prefix = result.folder.resolvingSymlinksInPath().path + "/"
                let path = file.resolvingSymlinksInPath().path
                let name = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : file.lastPathComponent
                location = first.line.map { "\(name):\($0)" } ?? name
            }
            return .checkFailed(message: first.message, location: location,
                                detail: first.context.isEmpty ? nil : first.context)
        }
        let tail = result.outcome.output.split(separator: "\n").suffix(8).joined(separator: "\n")
        return .checkFailed(message: result.pdf == nil ? "No PDF was produced (latexmk exited with status \(result.outcome.status))."
                                                       : "latexmk exited with status \(result.outcome.status).",
                            location: nil, detail: tail.isEmpty ? nil : tail)
    }

    private func zip(_ folder: URL, checked: Bool) {
        guard let destination else { return }
        DispatchQueue.main.async { if !self.cancelled { self.phase = .working("Writing the zip…") } }
        do {
            try SubmissionExport.zip(folder, to: destination)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? 0
            DispatchQueue.main.async {
                self.finish(.done(zip: destination, files: self.fileCount, bytes: bytes, checked: checked))
                self.cleanUp()
            }
        } catch {
            finish(.failed(error.localizedDescription))
        }
    }

    private func finish(_ phase: Phase) {
        if Thread.isMainThread {
            if !cancelled { self.phase = phase }
            process = nil
        } else {
            DispatchQueue.main.async { self.finish(phase) }
        }
    }

    /// After a failed check: write the zip all the same.
    func saveAnyway() {
        guard let folder = exportFolder else { return }
        phase = .working("Writing the zip…")
        Self.queue.async { self.zip(folder, checked: false) }
    }

    func cancel() {
        cancelled = true
        process?.cancel()
        cleanUp()
    }

    func cleanUp() {
        guard let folder = exportFolder else { return }
        exportFolder = nil
        let parent = folder.deletingLastPathComponent()
        Self.queue.async { try? FileManager.default.removeItem(at: parent) }
    }
}

/// File ▸ Export for Submission…: three options, a save panel, then progress and the result.
struct SubmissionExportSheet: View {
    @Bindable var project: ProjectModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportRemoveComments") private var removeComments = true
    @AppStorage("exportIncludeBib") private var includeBib = false
    @AppStorage("exportCheckCompiles") private var checkCompiles = true
    @State private var exporter = SubmissionExporter()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Export for Submission")
                    .font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            phaseView
            if !exporter.missing.isEmpty || !exporter.notes.isEmpty, exporter.phase != .options {
                VStack(alignment: .leading, spacing: 3) {
                    if !exporter.missing.isEmpty {
                        Text("Not found in the project (left as written): " + exporter.missing.joined(separator: ", "))
                    }
                    ForEach(exporter.notes, id: \.self) { Text($0) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 460)
        .onDisappear { exporter.cancel() }
    }

    private var subtitle: String {
        let main = project.mainFile?.lastPathComponent ?? "the main file"
        return "A zip of \(main) with its inputs inlined and only the files it uses, plus the .bbl of the last build, for arXiv or a publisher."
    }

    @ViewBuilder
    private var phaseView: some View {
        switch exporter.phase {
        case .options:
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Remove comments", isOn: $removeComments)
                Toggle("Include .bib files", isOn: $includeBib)
                Toggle("Check that it compiles", isOn: $checkCompiles)
            }
        case .working(let text):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text).foregroundStyle(.secondary)
            }
            .frame(minHeight: 40)
        case .checkFailed(let message, let location, let detail):
            VStack(alignment: .leading, spacing: 6) {
                Label("The exported files do not compile", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .fontWeight(.medium)
                Text((location.map { $0 + ": " } ?? "") + message)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    ScrollView {
                        Text(detail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
            }
        case .done(let zip, let files, let bytes, let checked):
            VStack(alignment: .leading, spacing: 4) {
                Label("Exported \(zip.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .fontWeight(.medium)
                Text("\(files) file\(files == 1 ? "" : "s"), \(bytes.formatted(.byteCount(style: .file)))"
                     + (checked ? ". It compiles." : "."))
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Spacer()
            switch exporter.phase {
            case .options:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { chooseDestination() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(project.mainFile == nil)
            case .working:
                Button("Cancel", role: .cancel) { exporter.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
            case .checkFailed:
                Button("Cancel", role: .cancel) { exporter.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Anyway") { exporter.saveAnyway() }
            case .done(let zip, _, _, _):
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([zip]) }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            case .failed:
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = project.root.lastPathComponent + "-submission.zip"
        panel.directoryURL = project.root.deletingLastPathComponent()
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporter.start(project: project,
                       options: .init(removeComments: removeComments, includeBib: includeBib),
                       check: checkCompiles, destination: url)
    }
}
