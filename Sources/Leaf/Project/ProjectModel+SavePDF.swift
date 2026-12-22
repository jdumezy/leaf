import AppKit
import UniformTypeIdentifiers

final class PDFSave {
    let document: ProjectDocument
    let main: URL
    var deferredAutosave = false
    fileprivate var staged: StagedPDF?

    init(document: ProjectDocument, main: URL) {
        self.document = document
        self.main = main
    }
}

extension ProjectModel {
    var canSavePDF: Bool { !isMarkdown && mainFile != nil && pdfSave == nil }

    func beginPDFSave() -> PDFSave? {
        guard canSavePDF, let mainFile else { return nil }
        let request = PDFSave(document: document, main: mainFile)
        pdfSave = request
        return request
    }

    func showSavePDFPanel() {
        guard let window = ProjectRegistry.shared.window(for: root), window.attachedSheet == nil,
              let request = beginPDFSave() else { return }
        let folderKey = "savePDFFolder:" + root.path
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = request.main.deletingPathExtension().lastPathComponent + ".pdf"
        let lastFolder = UserDefaults.standard.url(forKey: folderKey)
        panel.directoryURL = lastFolder.flatMap {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? $0 : nil
        } ?? root
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self, weak window] response in
            guard let self, self.pdfSave === request, let window else { return }
            guard response == .OK, let destination = panel.url else {
                self.finishPDFSave(request, "save panel cancelled")
                return
            }
            UserDefaults.standard.set(destination.deletingLastPathComponent(), forKey: folderKey)
            self.savePDF(request, to: destination, confirm: { [weak window] reply in
                guard let window else { return reply(false) }
                let alert = NSAlert()
                alert.messageText = "The document has errors. Save the last PDF anyway?"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Save Anyway")
                alert.beginSheetModal(for: window) { reply($0 == .alertSecondButtonReturn) }
            }, reportError: { [weak window] message in
                guard let window else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t Save PDF"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.beginSheetModal(for: window)
            })
        }
    }

    func savePDF(_ request: PDFSave, to destination: URL,
                 confirm: @escaping (@escaping (Bool) -> Void) -> Void,
                 reportError: @escaping (String) -> Void) {
        guard pdfSave === request else { return }
        guard containsPDFDocument(request) else { return finishPDFSave(request, "document removed") }
        let compiler = request.document.compiler
        let inputs = index.files(for: request.main).union(compiler.recordedPDFInputs)
            .union(tree.allFiles.lazy.map(\.url).filter { $0.pathExtension.lowercased() == "bib" })
        let dirty = buffers.values.filter { !$0.isMarkdown && $0.isDirty }

        let complete: (Compiler.State, Compiler.PDFArtifact?) -> Void = { [weak self, weak request] state, artifact in
            guard let self, let request, self.pdfSave === request else { return }
            if request.deferredAutosave { self.scheduleSourceAutosave() }
            guard self.containsPDFDocument(request) else { return self.finishPDFSave(request, "document removed") }
            guard state == .succeeded || state == .failed else { return self.finishPDFSave(request, "build stopped") }
            guard let artifact else { return self.finishPDFSave(request, "build produced no PDF") }
            let stagingError: Error?
            do {
                request.staged = try StagedPDF(source: artifact.url, destination: destination)
                stagingError = nil
            } catch {
                stagingError = error
            }
            let save: (Bool) -> Void = { [weak self, weak request] confirmed in
                guard let self, let request, self.pdfSave === request else { return }
                guard self.containsPDFDocument(request) else { return self.finishPDFSave(request, "document removed") }
                guard confirmed else {
                    return self.finishPDFSave(request, "PDF from build id=\(artifact.buildID) declined")
                }
                do {
                    if let stagingError { throw stagingError }
                    guard let staged = request.staged else { return self.finishPDFSave(request, "staged PDF unavailable") }
                    try staged.install()
                    self.finishPDFSave(request, "saved \(LeafLog.name(destination)) from build id=\(artifact.buildID)")
                } catch {
                    self.finishPDFSave(request, "copy failed for build id=\(artifact.buildID): \(error.localizedDescription)")
                    reportError(error.localizedDescription)
                }
            }
            if state == .failed { confirm(save) } else { save(true) }
        }

        if !dirty.contains(where: { inputs.contains($0.url) }),
           let artifact = compiler.currentPDF(main: request.main, inputs: inputs) {
            return complete(.succeeded, artifact)
        }
        for buffer in dirty { buffer.save() }
        if let unsaved = dirty.first(where: \.isDirty) {
            finishPDFSave(request, "source could not be saved: \(LeafLog.name(unsaved.url))")
            if !unsaved.hasConflict {
                reportError("Save your changes to \(unsaved.url.lastPathComponent) before exporting the PDF.")
            }
            return
        }
        if document === request.document {
            clearDiagnosticHolds()
            idleCompileWork?.cancel()
            idleCompileWork = nil
        }
        request.document.needsBuild = false
        compiler.runForPDF(completion: complete)
    }

    private func containsPDFDocument(_ request: PDFSave) -> Bool {
        document === request.document || inactive[request.main] === request.document
    }

    func finishPDFSave(_ request: PDFSave, _ result: String) {
        guard pdfSave === request else { return }
        pdfSave = nil
        request.staged = nil
        LeafLog.event("Save PDF \(LeafLog.name(request.main)): \(result.replacingOccurrences(of: "\n", with: " "))")
    }
}

/// Keep the result stable until the user responds to an error. Rename on the
/// destination volume so a failed copy or replacement leaves its old file intact.
private final class StagedPDF {
    private let directory: URL
    private let file: URL
    private let destination: URL

    init(source: URL, destination: URL) throws {
        self.destination = destination
        directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".leaf-save-" + UUID().uuidString, isDirectory: true)
        file = directory.appendingPathComponent("document.pdf")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try FileManager.default.copyItem(at: source, to: file)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func install() throws {
        guard rename(file.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }
}
