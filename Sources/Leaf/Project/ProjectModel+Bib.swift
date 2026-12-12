import Foundation
import LeafNet

extension ProjectModel {
    // MARK: Indexing

    /// Base names of the .bib files named by \bibliography{...} or \addbibresource{...} anywhere in the project.
    private func referencedBibliographies() -> Set<String> {
        var names = Set<String>()
        for node in tree.allFiles where node.url.pathExtension.lowercased() == "tex" {
            let text = buffers[node.url]?.storage.string
                ?? (try? String(contentsOf: node.url, encoding: .utf8)) ?? ""
            guard text.contains("\\bibliography") || text.contains("\\addbibresource") else { continue }
            for match in text.matches(of: /\\(?:bibliography|addbibresource)(?:\[[^\]]*\])?\{([^}]*)\}/) {
                for part in match.1.split(separator: ",") {
                    var name = (part.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
                    if name.lowercased().hasSuffix(".bib") { name = String(name.dropLast(4)) }
                    if !name.isEmpty { names.insert(name) }
                }
            }
        }
        return names
    }

    /// The .bib files to index: those the document names when it names any that exist here,
    /// so cryptobib's abbrev0-3 and crypto/crypto_crossref variants are not mixed. Otherwise
    /// all of them, keeping only crypto.bib when cryptobib's crossref twin sits next to it.
    private static func bibliographiesInUse(_ all: [URL], referenced: Set<String>) -> [URL] {
        let named = all.filter { referenced.contains($0.deletingPathExtension().lastPathComponent) }
        if !named.isEmpty { return named }
        return all.filter { url in
            url.lastPathComponent != "crypto_crossref.bib"
                || !FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
                    .appendingPathComponent("crypto.bib").path)
        }
    }

    func reindexBibliographies() {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "bibliography discovery") }
        let all = tree.allFiles.filter { $0.url.pathExtension.lowercased() == "bib" }.map(\.url)
        let bibs = Self.bibliographiesInUse(all, referenced: referencedBibliographies())
        let known = Set(indexedBibDates.keys)
        let current = Set(bibs)
        for removed in known.subtracting(current) {
            bib.removeFile(removed)
            indexedBibDates[removed] = nil
        }
        var toIndex: [URL] = []
        for url in bibs {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if indexedBibDates[url] != date {
                indexedBibDates[url] = date
                toIndex.append(url)
            }
        }
        guard !toIndex.isEmpty else { return }
        let index = bib
        DispatchQueue.global(qos: .userInitiated).async {
            for url in toIndex {
                if let data = try? Data(contentsOf: url) { index.setFile(url, contents: data) }
            }
            let count = index.count
            DispatchQueue.main.async { self.bibEntryCount = count }
        }
    }

    func checkCryptobib() {
        guard !cryptobibChecking else { return }
        // A project made from the LNCS template while offline: fetch the cryptobib it is missing.
        let pending = root.appendingPathComponent("cryptobib", isDirectory: true)
        if Connectivity.shared.isOnline,
           FileManager.default.fileExists(atPath: pending.path),
           !FileManager.default.fileExists(atPath: pending.appendingPathComponent("crypto.bib").path),
           let mainText = mainFile.flatMap({ text(of: $0) }), mainText.contains("cryptobib/crypto") {
            cryptobibChecking = true
            // crypto.bib plus whichever abbrevN.bib the document names.
            let named = mainText.matches(of: /cryptobib\/(abbrev[0-3])/).map { String($0.1) + ".bib" }
            let missing = (["crypto.bib"] + (named.isEmpty ? ["abbrev0.bib"] : named)).filter {
                !FileManager.default.fileExists(atPath: pending.appendingPathComponent($0).path)
            }
            Cryptobib.install(into: pending, files: missing) { [weak self] ok in
                guard let self else { return }
                self.cryptobibChecking = false
                if ok { self.flash("Cryptobib downloaded"); self.reindexBibliographies() }
            }
            return
        }
        let dirs = Cryptobib.locate(in: tree)
        guard !dirs.isEmpty, Connectivity.shared.isOnline else { return }
        // Stored in the app's defaults, not the project, so checking never writes into the project.
        let key = "cryptobibCheckedAt:" + root.path
        if let last = UserDefaults.standard.object(forKey: key) as? Date, Date().timeIntervalSince(last) < 24 * 3600 { return }
        let dirty = Set(buffers.filter { $0.value.isDirty }.map { $0.key.standardizedFileURL })
        cryptobibChecking = true
        let group = DispatchGroup()
        var updated = 0
        var complete = true
        for dir in dirs {
            group.enter()
            Cryptobib.update(dir: dir, skip: dirty) { outcome in
                updated += outcome.updated.count
                complete = complete && outcome.complete
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.cryptobibChecking = false
            // Retried at the next open (or reconnection) if any file could not be checked.
            if complete { UserDefaults.standard.set(Date(), forKey: key) }
            if updated > 0 {
                self.flash("Cryptobib updated (\(updated) files)")
                self.reindexBibliographies()
                self.reconcileEPrintImports()
            }
        }
    }

    /// Called when the network comes back: catches up on a cryptobib check missed offline.
    func networkBecameAvailable() {
        checkCryptobib()
    }

    // MARK: Adding entries

    /// The .bib that receives entries added from online search: one the main file uses
    /// (\bibliography / \addbibresource), never a shared database like cryptobib.
    func bibliographyForAdditions() -> URL? {
        let bibs = tree.allFiles.map(\.url).filter { $0.pathExtension.lowercased() == "bib" && !Self.isShared($0) }
        if let main = mainFile, let text = text(of: main) {
            let base = main.deletingLastPathComponent()
            var referenced: [URL] = []
            for m in text.matches(of: /\\(?:bibliography|addbibresource)(?:\[[^\]]*\])?\{([^}]+)\}/) {
                for name in m.1.split(separator: ",") {
                    var n = name.trimmingCharacters(in: .whitespaces)
                    if (n as NSString).pathExtension.isEmpty { n += ".bib" }
                    let url = base.appendingPathComponent(n).standardizedFileURL
                    if !Self.isShared(url), FileManager.default.fileExists(atPath: url.path) { referenced.append(url) }
                }
            }
            if let first = referenced.first { return first }
        }
        if let preferred = bibs.first(where: { ["biblio", "references", "refs", "bibliography"].contains($0.deletingPathExtension().lastPathComponent.lowercased()) }) {
            return preferred
        }
        return bibs.first
    }

    /// Adds an entry fetched online and returns the key to cite plus the file it is in.
    /// If the target .bib already has an entry with this DOI, that entry's key is reused and
    /// nothing is written. Otherwise the key is made unique across the project's bibliographies.
    /// Creates references.bib next to the main file if the project has none.
    func addOnlineEntry(_ bibtex: String, doi: String, preferredKey: String) -> (key: String, file: URL, added: Bool)? {
        let target = bibliographyForAdditions()
            ?? (mainFile ?? root.appendingPathComponent("main.tex")).deletingLastPathComponent()
                .appendingPathComponent("references.bib")
        if let buffer = buffers[target.standardizedFileURL] {
            buffer.save()
        }
        let text = (try? String(contentsOf: target, encoding: .utf8)) ?? ""
        if let existing = BibTools.existingKey(forDOI: doi, in: text) {
            return (existing, target, false)
        }
        let inFile = BibTools.keys(in: text)
        let key = BibTools.uniqueKey(preferredKey) { candidate in
            inFile.contains(candidate) || bib.search(candidate, limit: 5).contains { $0.key == candidate }
        }
        var entry = BibTools.sanitize(BibTools.prettyPrint(BibTools.rekey(bibtex, to: key)))
        if !entry.lowercased().contains("doi") {
            entry = entry.replacingOccurrences(of: "\n}$", with: ",\n  doi = {\(doi)}\n}", options: .regularExpression)
        }
        guard append(entry, to: target) else { return nil }
        return (key, target, true)
    }

    /// Appends an entry to a .bib, through its editor buffer when it is open (undoable, keeps
    /// its encoding and any symlink), otherwise on disk.
    private func append(_ entry: String, to target: URL) -> Bool {
        if let buffer = buffers[target.standardizedFileURL] {
            let storage = buffer.storage
            let end = storage.length
            let glue = end == 0 ? "" : storage.string.hasSuffix("\n\n") ? "" : storage.string.hasSuffix("\n") ? "\n" : "\n\n"
            storage.replaceCharacters(in: NSRange(location: end, length: 0), with: glue + entry + "\n")
            buffer.noteEdit()
            return buffer.save() || !buffer.isDirty
        }
        // Keep the file's encoding; never read an existing file as empty and overwrite it.
        var text = ""
        var encoding = String.Encoding.utf8
        if let data = FileManager.default.contents(atPath: target.path) {
            if let utf8 = String(data: data, encoding: .utf8) {
                text = utf8
            } else if let latin1 = String(data: data, encoding: .isoLatin1) {
                text = latin1
                encoding = .isoLatin1
            } else {
                return false
            }
        } else if FileManager.default.fileExists(atPath: target.path) {
            return false
        }
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        text += (text.isEmpty ? "" : "\n") + entry + "\n"
        do {
            // Through a symlinked .bib (shared bibliography) to the real file.
            try text.write(to: target.resolvingSymlinksInPath(), atomically: true, encoding: encoding)
            return true
        } catch {
            return false
        }
    }

    // MARK: ePrint

    private static func isShared(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return n.hasPrefix("crypto") || n.hasPrefix("abbrev")
    }

    /// The key and file of ePrint `number` when a .bib the document uses already has it.
    func existingEPrintKey(_ number: String, completion: @escaping ((key: String, file: URL)?) -> Void) {
        let files = Array(indexedBibDates.keys)
        DispatchQueue.global(qos: .userInitiated).async {
            for url in files {
                if let data = try? Data(contentsOf: url), let key = EPrint.key(of: number, in: data) {
                    DispatchQueue.main.async { completion((key, url)) }
                    return
                }
            }
            DispatchQueue.main.async { completion(nil) }
        }
    }

    /// Reuses an existing key for the paper or appends it with a cryptobib-style key.
    /// Calls back on the main queue.
    func addEPrint(_ paper: EPrint.Paper, completion: @escaping ((key: String, file: URL, added: Bool)?) -> Void) {
        let target = bibliographyForAdditions()
            ?? (mainFile ?? root.appendingPathComponent("main.tex")).deletingLastPathComponent()
                .appendingPathComponent("references.bib")
        if let buffer = buffers[target.standardizedFileURL], buffer.isDirty { _ = buffer.save() }
        let files = Array(Set(indexedBibDates.keys).union([target.standardizedFileURL]))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // cryptobib is ~40 MB: read once, search as bytes.
            let datas = files.compactMap { url in (try? Data(contentsOf: url)).map { (url, $0) } }
            if let hit = datas.lazy.compactMap({ url, data in EPrint.key(of: paper.number, in: data).map { ($0, url) } }).first {
                DispatchQueue.main.async { completion((hit.0, hit.1, false)) }
                return
            }
            let base = "EPRINT:" + EPrint.cryptobibKey(authors: paper.authors, year: paper.year)
            let taken = datas.reduce(into: Set<String>()) { $0.formUnion(EPrint.keys(in: $1.1)) }
            let key = BibTools.uniqueKey(base) { taken.contains($0.lowercased()) }
            DispatchQueue.main.async {
                guard let self else { return completion(nil) }
                completion(self.append(EPrint.entry(paper, key: key), to: target) ? (key, target, true) : nil)
            }
        }
    }

    /// Drops ePrint entries Leaf imported once cryptobib has the paper, citing cryptobib's key
    /// instead when it differs. An import whose key cryptobib now gives to another paper is
    /// renamed. Only entries under Leaf's import marker are touched.
    func reconcileEPrintImports() {
        let own = tree.allFiles.map(\.url).filter { $0.pathExtension.lowercased() == "bib" && !Self.isShared($0) }
        let crypto = indexedBibDates.keys.filter { Self.isShared($0) && $0.lastPathComponent.lowercased().hasPrefix("crypto") }
        guard !own.isEmpty, !crypto.isEmpty else { return }
        // Files with unsaved edits are left alone; they are checked again next time.
        let files: [(URL, String)] = own.compactMap { url in
            if let b = buffers[url.standardizedFileURL], b.isDirty { return nil }
            guard let text = text(of: url), text.contains(EPrint.marker) else { return nil }
            return (url, text)
        }
        guard !files.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let datas = crypto.compactMap { try? Data(contentsOf: $0) }
            let (edits, renames, dropped) = Self.reconciledImports(files, crypto: datas)
            guard !edits.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for (url, text) in edits { self.replaceContents(of: url, with: text) }
                for (old, new) in renames { self.renameCitations(old, to: new) }
                self.reindexBibliographies()
                if dropped > 0 {
                    self.flash("Cryptobib now has \(dropped) imported ePrint paper\(dropped == 1 ? "" : "s"): using its entr\(dropped == 1 ? "y" : "ies")")
                }
            }
        }
    }

    /// What `reconcileEPrintImports` changes, given the .bib files holding imports and
    /// cryptobib's data: new file contents, key renames (old, new), and how many were dropped.
    static func reconciledImports(_ files: [(URL, String)], crypto datas: [Data])
        -> (edits: [(URL, String)], renames: [(String, String)], dropped: Int) {
        var edits: [(URL, String)] = []
        var renames: [(String, String)] = []
        var dropped = 0
        let taken = datas.reduce(into: Set<String>()) { $0.formUnion(EPrint.keys(in: $1)) }
        for (url, original) in files {
            var text = ""
            var cursor = original.startIndex
            for imp in EPrint.imports(in: original) {
                text += original[cursor..<imp.range.lowerBound]
                cursor = imp.range.upperBound
                let block = String(original[imp.range])
                if let key = datas.lazy.compactMap({ EPrint.key(of: imp.number, in: $0) }).first {
                    dropped += 1   // cryptobib has it: leave the block out
                    if key.lowercased() != imp.key.lowercased() { renames.append((imp.key, key)) }
                } else if taken.contains(imp.key.lowercased()) {
                    // cryptobib gave this key to another paper: rename ours.
                    let inFile = Set(BibTools.keys(in: original).map { $0.lowercased() })
                    let key = BibTools.uniqueKey(imp.key) { c in
                        inFile.contains(c.lowercased()) || taken.contains(c.lowercased())
                    }
                    text += block.replacingOccurrences(of: "{" + imp.key + ",", with: "{" + key + ",")
                    renames.append((imp.key, key))
                } else {
                    text += block
                }
            }
            text += original[cursor...]
            if text != original { edits.append((url, text)) }
        }
        return (edits, renames, dropped)
    }

    /// Whole-file replacement through the editor buffer when open (one undo step), else on disk.
    private func replaceContents(of url: URL, with text: String) {
        if let buffer = buffers[url.standardizedFileURL] {
            let storage = buffer.storage
            guard storage.string != text else { return }
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
            buffer.noteEdit()
            _ = buffer.save()
        } else {
            try? text.write(to: url.resolvingSymlinksInPath(), atomically: true, encoding: .utf8)
        }
    }

    /// Replaces a key in the key lists of citation commands across the project's .tex files.
    private func renameCitations(_ old: String, to new: String) {
        for node in tree.allFiles where node.url.pathExtension.lowercased() == "tex" {
            guard let text = text(of: node.url), text.contains(old) else { continue }
            let renamed = Self.renamingCitation(old, to: new, in: text)
            if renamed != text { replaceContents(of: node.url, with: renamed) }
        }
    }

    static func renamingCitation(_ old: String, to new: String, in text: String) -> String {
        var out = ""
        var cursor = text.startIndex
        let pattern = /\\(?:[A-Za-z]*[Cc]ite[A-Za-z]*|nocite)\*?(?:\[[^\]]*\]){0,2}\{([^}]*)\}/
        for m in text.matches(of: pattern) {
            let keys = m.1.split(separator: ",", omittingEmptySubsequences: false).map { part -> String in
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.lowercased() == old.lowercased() else { return String(part) }
                return String(part).replacingOccurrences(of: trimmed, with: new)
            }
            out += text[cursor..<m.1.startIndex]
            out += keys.joined(separator: ",")
            cursor = m.1.endIndex
        }
        out += text[cursor...]
        return out
    }
}
