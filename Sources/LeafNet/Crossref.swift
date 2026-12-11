import Foundation

/// Online paper search through Crossref's public REST API (https://api.crossref.org),
/// and BibTeX through DOI content negotiation (https://doi.org).
public enum Crossref {
    public struct Hit: Identifiable, Hashable, Sendable {
        public var doi: String
        public var title: String
        public var authors: String     // family names, comma separated
        public var venue: String
        public var year: String
        public var id: String { doi }
    }

    /// Short timeouts: this runs while the user waits in the citation popup.
    nonisolated(unsafe) public static var session = Net.makeSession(requestTimeout: 8, resourceTimeout: 15)

    public static func searchURL(_ query: String, rows: Int = 12) -> URL {
        var components = URLComponents(string: "https://api.crossref.org/works")!
        components.queryItems = [
            URLQueryItem(name: "query.bibliographic", value: query),
            URLQueryItem(name: "rows", value: String(rows)),
            URLQueryItem(name: "select", value: "DOI,title,author,container-title,issued"),
        ]
        return components.url!
    }

    /// Parses a Crossref `/works` answer. Throws when it is not one.
    public static func parse(_ data: Data) throws -> [Hit] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let items = message["items"] as? [[String: Any]] else { throw NetError.badResponse }
        var hits: [Hit] = []
        var seen = Set<String>()
        for item in items {
            let doi = (item["DOI"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let title = clean((item["title"] as? [String])?.first ?? "")
            guard !doi.isEmpty, !title.isEmpty, seen.insert(doi.lowercased()).inserted else { continue }
            let authors = (item["author"] as? [[String: Any]] ?? [])
                .compactMap { ($0["family"] as? String) ?? ($0["name"] as? String) }
                .joined(separator: ", ")
            let venue = clean((item["container-title"] as? [String])?.first ?? "")
            let parts = ((item["issued"] as? [String: Any])?["date-parts"] as? [[Any]])?.first
            let year = (parts?.first as? Int).map(String.init) ?? ""
            hits.append(Hit(doi: doi, title: title, authors: authors, venue: venue, year: year))
        }
        return hits
    }

    /// Searches Crossref. `completion` runs on the main queue, exactly once, unless the task
    /// is cancelled (then it is not called at all, so a stale answer never lands).
    @discardableResult
    public static func search(_ query: String,
                              completion: @escaping @Sendable (Result<[Hit], NetError>) -> Void) -> URLSessionTask {
        let task = session.dataTask(with: searchURL(query)) { data, response, error in
            if Net.isCancelled(error) { return }
            let result: Result<[Hit], NetError>
            if let failure = Net.classify(error: error, response: response) {
                result = .failure(failure)
            } else if let data, let hits = try? parse(data) {
                result = .success(hits)
            } else {
                result = .failure(.badResponse)
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }

    /// The BibTeX record for a DOI, as doi.org serves it. Same callback rules as `search`.
    @discardableResult
    public static func bibtex(doi: String,
                              completion: @escaping @Sendable (Result<String, NetError>) -> Void) -> URLSessionTask? {
        let path = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? doi
        guard let url = URL(string: "https://doi.org/" + path) else {
            DispatchQueue.main.async { completion(.failure(.badResponse)) }
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("application/x-bibtex; charset=utf-8", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request) { data, response, error in
            if Net.isCancelled(error) { return }
            let result: Result<String, NetError>
            if let failure = Net.classify(error: error, response: response) {
                result = .failure(failure)
            } else if let data {
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // Must be a BibTeX entry, not an HTML landing page.
                result = text.hasPrefix("@") && text.contains("{") ? .success(text) : .failure(.badResponse)
            } else {
                result = .failure(.badResponse)
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }

    /// Crossref titles may carry JATS/HTML markup (<i>, <sub>) and runs of whitespace.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
