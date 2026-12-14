import CoreGraphics
import Foundation
import Vellum

extension ProjectModel {
    func scheduleIdleCompile() {
        idleCompileWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak document] in
            guard let self, self.document === document else { return }
            self.idleCompileWork = nil
            self.compiler.run(clean: false, automatic: true)
        }
        idleCompileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// latexmk finished: show its PDF unless you typed since it started (then the live pages are
    /// newer), and start or refresh the live engine with its .aux/.bbl.
    func buildFinished() {
        if !comparison.active, let pdf = compiler.pdfURL {
            let typedSince = live.state == .live && (live.lastEditAt.map { $0 > compiler.startedAt } ?? false)
            // While the live preview runs, a build started by a pause in typing only refreshes its
            // references (reload below): swapping its PDF in would redraw every page for nothing
            // (and, for pdfLaTeX projects, flip between two typesettings). Run and ⌘S do show it.
            let quietBuild = live.state == .live && compiler.diagnosticsAreAutomatic && displayedPDF != nil
            if !typedSince, !quietBuild, displayedPDF?.url != pdf || compiler.pdfGeneration != document.lastShownBuild {
                document.lastShownBuild = compiler.pdfGeneration
                show(pdf)
            }
        }
        guard compiler.state == .succeeded || compiler.pdfURL != nil else { return }
        if compiler.state == .succeeded {
            live.retryIfPossible(changed: compiler.producedPDF || document.liveReferences != compiler.references)
        }
        refreshEngineChoice(rebuild: false)
        startLivePreview()
    }

    func liveProducedPDF() {
        if let url = live.fullPDF {
            if comparison.active { comparison.liveReady() }
            show(url, origin: .live(live.fullGeneration))
        }
    }

    func show(_ url: URL, origin: PageOrigin? = nil, in target: ProjectDocument? = nil) {
        let target = target ?? document
        displayCounter += 1
        target.live.clearPageUpdate()
        let origin = origin ?? .built(target.compiler.pdfGeneration)
        let map: SyncTeX.Map?
        switch origin {
        case .live: map = nil
        case .comparison: map = SyncTeX.Map(pdf: url)
        case .built: map = target.compiler.syncMap
        }
        var shown = DisplayedPDF(url: url, generation: displayCounter, origin: origin, map: map)
        if case .live = origin, url == target.live.fullPDF {
            shown.liveIndex = target.live.fullIndex
            shown.glyphPages = target.live.glyphPages
        }
        if case .comparison = origin { shown.stage = target.comparison.displayedBuild?.source }
        target.displayedPDF = shown
    }

    var dirtyTexts: [URL: String] {
        Dictionary(uniqueKeysWithValues: buffers.values.filter(\.isDirty).map { ($0.url, $0.text) })
    }

    /// Re-evaluate the *effective* choice, including changes to rc and magic
    /// comments. Changing the setting behind an override is a no-op.
    func refreshEngineChoice(rebuild: Bool = true) {
        guard let mainFile else { return }
        let choice = compiler.choice(for: mainFile)
        let previous = document.engineChoice
        if previous != choice { document.engineChoice = choice }
        guard previous?.title != choice.title else { return }
        live.reset()
        if comparison.active { comparison.restart() }
        else if rebuild { compiler.run(clean: true) }
    }

    /// Builds, window focus and Compare can all ask for a preview. Reconcile
    /// with the running session, even before its first page has arrived.
    func startLivePreview() {
        previewRetry?.cancel()
        previewRetry = nil
        guard previewAllowed, !documentSwitch.pending, settings.liveCompile,
              let main = mainFile, let pdf = compiler.pdfURL, let choice = document.engineChoice else { return }
        if live.isRunning {
            if let references = compiler.references, document.liveReferences != references {
                document.liveReferences = references
                live.reload(aux: compiler.buildDirectory)
            }
            return
        }
        guard live.prepareToStart() else {
            let retry = DispatchWorkItem { [weak self, weak document] in
                guard let self, self.document === document else { return }
                self.startLivePreview()
                if self.previewRetry == nil && !self.live.isRunning { self.comparison.fallback() }
            }
            previewRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: retry)
            return
        }
        document.liveReferences = compiler.references
        live.start(root: root, main: main, choice: choice, aux: compiler.buildDirectory,
                   buffers: comparison.buffers(over: dirtyTexts),
                   pages: CGPDFDocument(pdf as CFURL)?.numberOfPages ?? 0)
    }

    func stopLivePreview() {
        let interrupted = live.isRunning || previewRetry != nil || idleCompileWork != nil
        previewRetry?.cancel()
        previewRetry = nil
        live.stop()
        if interrupted { previewStopped() }
    }

    /// Handover can interrupt an edit after autosave, or even before the
    /// previous helper exits and this window's launch retry can run.
    func previewStopped(outstandingEdit: Bool = false) {
        if comparison.active {
            comparison.fallback(after: 0.6)
        } else if outstandingEdit || idleCompileWork != nil {
            idleCompileWork?.cancel()
            idleCompileWork = nil
            compiler.run(clean: false, automatic: true)
        }
    }
}
