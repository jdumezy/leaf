import AppKit

extension ProjectModel {
    // MARK: Files

    var currentBuffer: TextBuffer? { selectedFile.flatMap { buffers[$0] } }

    func select(_ url: URL) {
        let url = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" || ["png", "jpg", "jpeg", "gif"].contains(ext) {
            NSWorkspace.shared.open(url)
            return
        }
        if buffers[url] == nil {
            guard let buffer = TextBuffer(url: url) else {
                LeafLog.event("could not open \(LeafLog.name(url))")
                return
            }
            LeafLog.event("opened \(LeafLog.name(url)) (\(buffer.storage.length / 1024) KB)")
            buffer.onEdit = { [weak self, weak buffer] in
                guard let self, let buffer else { return }
                self.bufferEdited(buffer)
            }
            buffer.onTextChange = { [weak self, weak buffer] range, text in
                guard let self, let buffer, !buffer.isMarkdown else { return }
                self.lastChange = (buffer.url.standardizedFileURL, range, text)
                self.comparison.edit(buffer, range: range, text: text)
                for (main, other) in self.inactive where other.comparison.active && self.index.files(for: main).contains(buffer.url) {
                    other.comparison.edit(buffer, range: range, text: text)
                }
            }
            buffer.onConflict = { [weak self, weak buffer] in
                guard let self, let buffer else { return }
                self.conflictFile = buffer.url
            }
            buffers[url] = buffer
        }
        if !openTabs.contains(url) {
            let after = selectedFile.flatMap { openTabs.firstIndex(of: $0) }.map { $0 + 1 } ?? openTabs.count
            openTabs.insert(url, at: after)
        }
        if selectedFile != url { LeafLog.note("tab \(url.lastPathComponent)") }
        selectedFile = url
        followTab()
        lintDiagnostics = []
        scheduleAnalysis()
        saveTabs()
    }

    // MARK: Tabs

    func closeTab(_ url: URL) {
        guard let index = openTabs.firstIndex(of: url) else { return }
        LeafLog.note("closed tab \(url.lastPathComponent)")
        if let buffer = buffers[url] {
            buffer.save()
            // Unsaved edits that clash with the disk: decide first, don't drop them.
            if buffer.hasConflict { conflictFile = url; return }
            buffer.isClosed = true
        }
        openTabs.remove(at: index)
        buffers[url] = nil
        if selectedFile == url {
            selectedFile = nil
            if !openTabs.isEmpty { select(openTabs[min(index, openTabs.count - 1)]) }
        }
        saveTabs()
    }

    /// Whether ⌘W closes a tab (true) or the window (false).
    var hasCurrentTab: Bool { selectedFile.map { openTabs.contains($0) } ?? false }

    /// Closes the current tab and reports whether the shortcut was handled.
    @discardableResult
    func closeCurrentTab() -> Bool {
        guard let current = selectedFile, openTabs.contains(current) else { return false }
        closeTab(current)
        return true
    }

    func selectTab(offset: Int) {
        guard !openTabs.isEmpty else { return }
        let index = selectedFile.flatMap { openTabs.firstIndex(of: $0) } ?? 0
        select(openTabs[(index + offset + openTabs.count) % openTabs.count])
    }

    func moveTab(_ url: URL, before target: URL) {
        guard url != target, let from = openTabs.firstIndex(of: url) else { return }
        openTabs.remove(at: from)
        let to = openTabs.firstIndex(of: target) ?? openTabs.count
        openTabs.insert(url, at: to)
        saveTabs()
    }

    /// A file went away or moved: drop (or re-point) its tabs, including those inside a moved folder.
    private func fileVanished(_ url: URL, movedTo target: URL? = nil) {
        let prefix = url.path + "/"
        let affected = openTabs.filter { $0 == url || $0.path.hasPrefix(prefix) }
        guard !affected.isEmpty else { return }
        let wasSelected = selectedFile
        for tab in affected {
            let index = openTabs.firstIndex(of: tab)!
            let buffer = buffers.removeValue(forKey: tab)
            if let target {
                // Moved or renamed: the buffer (and any unsaved edits) follows the file.
                let moved = URL(fileURLWithPath: target.path + tab.path.dropFirst(url.path.count)).standardizedFileURL
                openTabs[index] = moved
                if let buffer {
                    buffer.moved(to: moved)
                    buffers[moved] = buffer
                }
            } else {
                openTabs.remove(at: index)
                if let buffer {
                    buffer.isClosed = true   // a pending autosave must not re-create the deleted file
                    if buffer.isDirty, let copy = Self.recover(buffer) {
                        flash("\(tab.lastPathComponent) was deleted with unsaved edits; they were saved to \(copy.path)")
                    }
                }
            }
        }
        if let wasSelected, affected.contains(wasSelected) {
            selectedFile = nil
            if let target {
                let moved = URL(fileURLWithPath: target.path + wasSelected.path.dropFirst(url.path.count)).standardizedFileURL
                select(moved)
            } else if let first = openTabs.first {
                select(first)
            }
        }
        saveTabs()
    }

    /// Writes a deleted file's unsaved text to ~/Library/Application Support/Leaf/Recovered.
    private static func recover(_ buffer: TextBuffer) -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = support.appendingPathComponent("Leaf/Recovered", isDirectory: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = buffer.url.deletingPathExtension().lastPathComponent + " " + stamp + "." + buffer.url.pathExtension
        let copy = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try buffer.text.write(to: copy, atomically: true, encoding: .utf8)
            return copy
        } catch {
            return nil
        }
    }

    func projectPath(_ file: URL) -> String {
        String(file.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
    }

    private var tabsKey: String { "openTabs:" + root.path }

    private func saveTabs() {
        let relative = openTabs.map(projectPath)
        UserDefaults.standard.set(relative, forKey: tabsKey)
        UserDefaults.standard.set(selectedFile.map(projectPath), forKey: tabsKey + ":selected")
    }

    func restoreTabs(resuming: Bool) {
        let saved = UserDefaults.standard.stringArray(forKey: tabsKey) ?? []
        let selected = UserDefaults.standard.string(forKey: tabsKey + ":selected")
        for rel in saved {
            let url = root.appendingPathComponent(rel).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) { select(url) }
        }
        if resuming && saved.isEmpty { return }
        if !resuming, index.documents.count > 1, let mainFile {
            select(mainFile)
        } else if let selected, case let url = root.appendingPathComponent(selected).standardizedFileURL,
           openTabs.contains(url) {
            select(url)
        } else if let main = mainFile {
            select(main)
        }
    }

    func reveal(file: URL, line: Int, column: Int = 0, length: Int = 0, insertAbove: String? = nil) {
        let file = file.standardizedFileURL, line = max(0, line)
        select(file)
        guard let buffer = currentBuffer, buffer.url == file else { return }
        if let comment = insertAbove {
            guard let indent = buffer.insertComment(comment, above: line) else {
                flash("Couldn’t find where that text comes from in the source.")
                return
            }
            revealRequest = RevealRequest(file: file, line: line, column: indent, length: comment.utf16.count)
        } else {
            revealRequest = RevealRequest(file: file, line: line, column: column, length: length)
        }
    }

    // MARK: File changes

    func filesChanged(_ urls: [URL]) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "project file watcher") }
        let paths = Set(urls.lazy.filter { !$0.path.hasSuffix("/.git/index.lock") }.map(\.standardizedFileURL))
        guard !paths.isEmpty else { return }
        var treeChanged = false
        var reloaded = false
        var bibChanged = false
        for url in paths {
            if url.path.contains("/.git/") { continue }
            if let buffer = buffers[url] {
                if !FileManager.default.fileExists(atPath: url.path) {
                    fileVanished(url)
                    treeChanged = true
                } else if buffer.reloadFromDiskIfChanged() {
                    if !buffer.isMarkdown { reloaded = true }
                }
            } else if !FileNode.isHidden(url) {
                treeChanged = true
            }
            if url.pathExtension == "bib" { bibChanged = true }
        }
        if treeChanged {
            tree = FileNode.scan(root)
        }
        if bibChanged { reindexBibliographies() }
        let analysisInputChanged = treeChanged && paths.contains { ["tex", "sty", "ltx"].contains($0.pathExtension.lowercased()) }
        if paths.contains(where: { ["latexmkrc", ".latexmkrc"].contains($0.lastPathComponent) || $0 == mainFile }) {
            refreshEngineChoice()
        }
        let sourcesChanged = treeChanged && Set(texFiles) != index.texFiles
        if reloaded || analysisInputChanged || sourcesChanged { scheduleAnalysis() }
        if let mainFile, comparison.active, paths.contains(where: { buffers[$0] == nil && index.files(for: mainFile).contains($0) }) {
            comparison.refresh()
        }
        git.refresh()
    }

    // MARK: File operations

    struct NewItemRequest: Identifiable {
        let id = UUID()
        var folder: Bool
        var parent: URL
    }

    func beginNewItem(folder: Bool, in parent: URL? = nil) {
        let base = parent ?? selectedFile?.deletingLastPathComponent() ?? root
        newItemRequest = NewItemRequest(folder: folder, parent: base)
    }

    func createItem(named name: String, folder: Bool, in parent: URL) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/") || folder == false else { return }
        let url = parent.appendingPathComponent(trimmed)
        LeafLog.event("new \(folder ? "folder" : "file") \(url.path)")
        do {
            if folder {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !FileManager.default.fileExists(atPath: url.path) else { NSSound.beep(); return }
                try Data().write(to: url)
            }
        } catch {
            NSSound.beep()
            return
        }
        tree = FileNode.scan(root)
        if !folder { select(url) }
    }

    func rename(_ url: URL, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return }
        let target = url.deletingLastPathComponent().appendingPathComponent(trimmed)
        move(url, to: target)
    }

    func move(_ url: URL, into folder: URL) {
        let target = folder.appendingPathComponent(url.lastPathComponent)
        guard target != url, !folder.path.hasPrefix(url.path + "/") else { return }
        move(url, to: target)
    }

    private func move(_ url: URL, to target: URL) {
        guard !FileManager.default.fileExists(atPath: target.path) else { NSSound.beep(); return }
        saveAll()  // also covers open files inside a moved folder
        do { try FileManager.default.moveItem(at: url, to: target) } catch {
            LeafLog.event("move failed: \(url.path) to \(target.path): \(error.localizedDescription)")
            NSSound.beep(); return
        }
        LeafLog.event("moved \(url.path) to \(target.path)")
        fileVanished(url, movedTo: target)
        tree = FileNode.scan(root)
        if let old = defaultDocument, old == url || old.path.hasPrefix(url.path + "/") {
            let moved = URL(fileURLWithPath: target.path + old.path.dropFirst(url.path.count))
            settings.mainFile = projectPath(moved)
        }
        scheduleAnalysis()
    }

    /// Copies files dropped from Finder into a folder of the project.
    func importItems(_ urls: [URL], into folder: URL) {
        for url in urls {
            let source = url.standardizedFileURL
            if source.path.hasPrefix(root.path + "/") {
                move(source, into: folder)
                continue
            }
            var target = folder.appendingPathComponent(source.lastPathComponent)
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let base = source.deletingPathExtension().lastPathComponent
                let ext = source.pathExtension
                target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            try? FileManager.default.copyItem(at: source, to: target)
        }
        tree = FileNode.scan(root)
        scheduleAnalysis()
    }

    func moveToTrash(_ url: URL) {
        saveAll()
        do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch {
            LeafLog.event("move to Trash failed: \(url.path): \(error.localizedDescription)")
            NSSound.beep(); return
        }
        LeafLog.event("moved \(url.path) to the Trash")
        fileVanished(url)
        tree = FileNode.scan(root)
        scheduleAnalysis()
    }

    func setMainFile(_ url: URL) {
        guard index.documents.contains(url) else { return }
        settings.mainFile = projectPath(url)
    }

    func text(of url: URL) -> String? {
        if let buffer = buffers[url.standardizedFileURL] { return buffer.text }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
