import CoreGraphics
import Foundation

extension ProjectModel {
    func scheduleIdleCompile() {
        idleCompileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.idleCompileWork = nil
            self?.compiler.run(clean: false, automatic: true)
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
            if !typedSince, !quietBuild, displayedPDF?.url != pdf || compiler.pdfGeneration != lastShownBuild {
                lastShownBuild = compiler.pdfGeneration
                show(pdf)
            }
        }
        guard compiler.state == .succeeded || compiler.pdfURL != nil else { return }
        if compiler.state == .succeeded { live.retryIfPossible() }
        if live.state == .live {
            live.reload(aux: compiler.buildDirectory)
        } else {
            startLivePreview()
        }
    }

    func liveProducedPDF() {
        if let url = live.fullPDF {
            if comparison.active { comparison.liveReady() }
            show(url)
        }
    }

    func show(_ url: URL) {
        displayCounter += 1
        displayedPDF = DisplayedPDF(url: url, generation: displayCounter)
    }

    var dirtyTexts: [URL: String] {
        Dictionary(uniqueKeysWithValues: buffers.values.filter(\.isDirty).map { ($0.url, $0.text) })
    }

    /// Starts the live engine for this project if it can run (called after builds and when the
    /// window comes to the front; only the frontmost project keeps one).
    func startLivePreview() {
        guard settings.liveCompile, !live.isRunning, let main = mainFile, compiler.pdfURL != nil else { return }
        live.start(root: root, main: main, engine: compiler.effectiveEngine(for: main), aux: compiler.buildDirectory,
                   buffers: comparison.buffers(over: dirtyTexts),
                   pages: CGPDFDocument(compiler.pdfURL! as CFURL)?.numberOfPages ?? 0)
    }

    func stopLivePreview() { live.stop() }
}
