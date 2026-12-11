import Foundation

enum TeXEngine: String, Codable, CaseIterable, Identifiable {
    case lualatex, pdflatex
    var id: String { rawValue }
    var title: String {
        switch self {
        case .lualatex: "LuaLaTeX"
        case .pdflatex: "pdfLaTeX"
        }
    }
    /// latexmk flag selecting the engine.
    var latexmkFlag: String {
        switch self {
        case .lualatex: "-lualatex"
        case .pdflatex: "-pdf"
        }
    }
}

enum DocumentLanguage: String, Codable, CaseIterable, Identifiable {
    case enUS = "en_US"
    case frFR = "fr_FR"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .enUS: "English (US)"
        case .frFR: "French (France)"
        }
    }
}

/// Per-project settings, stored in `<project>/.leaf.json` only once changed from the defaults.
struct ProjectSettings: Codable, Equatable {
    var engine: TeXEngine = .lualatex
    var language: DocumentLanguage = .enUS
    /// Relative path of the main file when overridden by the user.
    var mainFile: String?
    /// Recompile automatically after edits (otherwise only Run / ⌘S).
    var liveCompile: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decodeIfPresent(TeXEngine.self, forKey: .engine) ?? .lualatex
        language = try c.decodeIfPresent(DocumentLanguage.self, forKey: .language) ?? .enUS
        mainFile = try c.decodeIfPresent(String.self, forKey: .mainFile)
        liveCompile = try c.decodeIfPresent(Bool.self, forKey: .liveCompile) ?? true
    }

    static let fileName = ".leaf.json"

    static func load(from root: URL) -> ProjectSettings {
        let url = root.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder.leaf.decode(ProjectSettings.self, from: data)
        else { return ProjectSettings() }
        return settings
    }

    func save(to root: URL) {
        let url = root.appendingPathComponent(Self.fileName)
        if self == ProjectSettings(), !FileManager.default.fileExists(atPath: url.path) { return }
        if let data = try? JSONEncoder.leaf.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

extension JSONDecoder {
    static let leaf: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

extension JSONEncoder {
    static let leaf: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}
