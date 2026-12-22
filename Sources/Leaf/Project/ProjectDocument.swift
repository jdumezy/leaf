import Foundation
import Vellum

/// State that follows the typeset document, independent of the editor tabs.
/// A stopped Sprig client retains its last complete PDF, but no snapshots.
@Observable
final class ProjectDocument {
    let compiler: Compiler
    let comparison: PDFComparison
    let live: Sprig
    var outline: [OutlineItem] = []
    var displayedPDF: ProjectModel.DisplayedPDF?
    var forwardRequest: RevealRequest?
    var lastShownBuild = -1
    var engineChoice: Compiler.EngineChoice?
    @ObservationIgnored var position: VellumView.Position?
    @ObservationIgnored var liveReferences: Compiler.References?
    @ObservationIgnored var needsBuild = false

    init(root: URL, main: URL?, defaultDocument: URL?, settings: ProjectSettings) {
        compiler = Compiler(root: root, secondary: main == defaultDocument ? nil : main)
        compiler.mainFile = main
        compiler.engine = settings.engine
        comparison = PDFComparison(root: root)
        live = Sprig(project: root)
        if let main { engineChoice = compiler.choice(for: main) }
    }

    func close() {
        forwardRequest = nil
        compiler.stop()
        live.stop()
        comparison.close()
    }
}

/// All start paths (including window focus, Compare and late builds) observe
/// the same pending switch. Only the last selection can pass the gate.
final class DocumentSwitch {
    private var work: DispatchWorkItem?
    var pending: Bool { work != nil }

    func cancel() {
        work?.cancel()
        work = nil
    }

    func schedule(delay: TimeInterval = 0.4, action: @escaping () -> Void) {
        cancel()
        let next = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.work = nil
            action()
        }
        work = next
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: next)
    }
}

extension ProjectModel {
    func connectDocument() {
        compiler.comparisonRun = { [weak self, weak document] in
            guard let self, self.document === document, self.comparison.active, !self.live.isRunning else { return false }
            self.comparison.fallback()
            return true
        }
        compiler.onFinish = { [weak self, weak document] in
            guard let self, let document else { return }
            if self.document === document {
                self.buildFinished()
            } else if !document.comparison.active, let pdf = document.compiler.pdfURL {
                self.show(pdf, in: document)
            }
        }
        live.onFallback = { [weak self, weak document] outstandingEdit in
            guard let self, self.document === document else { return }
            if let delay = self.live.retryDelay {
                self.startLivePreview()
                // Let the first restart take the latest buffers directly.
                // Keep the build path available during longer pauses.
                if delay == 0, self.live.isRunning || self.previewRetry != nil { return }
            }
            self.previewStopped(outstandingEdit: outstandingEdit)
        }
        live.onError = { [weak comparison] file, line, message in
            comparison?.liveError(file: file, line: line, message: message) ?? false
        }
        live.onFullPDF = { [weak self, weak document] in
            guard let self, self.document === document else { return }
            self.liveProducedPDF()
        }
        comparison.open(self)
    }

    func followTab(unpinning: Bool = false) {
        guard !restoringTabs, let file = selectedFile,
              let target = index.resolve(file, recent: recentDocuments, defaultDocument: defaultDocument, pinned: pinned)
        else { return }
        activate(target.url, reason: unpinning ? "pin off, " + target.reason : target.reason)
    }

    func togglePin() {
        pinned.toggle()
        LeafLog.event("document pin \(pinned ? "on" : "off")")
        if !pinned { followTab(unpinning: true) }
    }

    func activate(_ file: URL?, reason: String) {
        guard mainFile != file, file.map(index.documents.contains) ?? true else { return }
        documentSwitch.cancel()
        if let mainFile, index.documents.contains(mainFile) {
            // The outgoing document can finish a saved edit in the background.
            // Only the foreground document keeps Git observers and a live session.
            document.forwardRequest = nil
            document.comparison.suspendWatching()
            stopLivePreview()
            inactive[mainFile] = document
        } else {
            previewRetry?.cancel()
            idleCompileWork?.cancel()
            idleCompileWork = nil
            document.close()
        }
        document = file.flatMap { inactive.removeValue(forKey: $0) }
            ?? ProjectDocument(root: root, main: file, defaultDocument: initialDefault, settings: settings)
        compiler.engine = settings.engine
        if let file {
            let choice = compiler.choice(for: file)
            if choice.title != document.engineChoice?.title { live.reset() }
            document.engineChoice = choice
        }
        connectDocument()
        pdfSelection = nil
        pdfSyncTarget = nil
        caretDiagnostic = nil
        LeafLog.event("active document: \(file.map(LeafLog.name) ?? "none") (\(reason))")
        scheduleAnalysis()
        guard let file else { return }
        recentDocuments.removeAll { $0 == file }
        recentDocuments.insert(file, at: 0)
        documentSwitch.schedule { [weak self, weak document] in
            guard let self, self.document === document else { return }
            self.resumeDocument()
        }
    }

    private func resumeDocument() {
        if comparison.enabled {
            comparison.refresh()
            if comparison.active { return }
        }
        // An edit made during the switch will build after saving. Starting
        // latexmk now would read the old file and immediately be superseded.
        if !document.needsBuild && !compiler.isRunning { compiler.run(clean: false, automatic: true) }
        startLivePreview()
    }

    func closeProject() {
        if let pdfSave { finishPDFSave(pdfSave, "window closed") }
        previewAllowed = false
        cancelAutosave()
        previewRetry?.cancel()
        documentSwitch.cancel()
        idleCompileWork?.cancel()
        document.close()
        inactive.values.forEach { $0.close() }
    }

    /// Keep a valid default stable when an unrelated document appears.
    func updateDocuments(_ next: MainFile) {
        guard next != index else { return }
        let previous = index
        index = next
        let documents = next.documents
        for (file, old) in inactive where !documents.contains(file) {
            old.close()
            inactive[file] = nil
        }
        recentDocuments.removeAll { !documents.contains($0) }
        if documents.count < 2 { pinned = false }
        let configured = settings.mainFile.map { root.appendingPathComponent($0).standardizedFileURL }
        defaultDocument = [configured, defaultDocument, next.preferred].compactMap { $0 }.first(where: documents.contains)
        if initialDefault == nil { initialDefault = defaultDocument }
        if mainFile.map(documents.contains) != true {
            activate(defaultDocument, reason: "default")
        } else if let file = selectedFile {
            let before = previous.resolve(file, recent: recentDocuments, defaultDocument: defaultDocument, pinned: pinned)
            let after = next.resolve(file, recent: recentDocuments, defaultDocument: defaultDocument, pinned: pinned)
            if before?.url != after?.url { followTab() }
        }
        if let mainFile, comparison.active, previous.files(for: mainFile) != next.files(for: mainFile) {
            comparison.refresh(retry: true)
        }
    }
}
