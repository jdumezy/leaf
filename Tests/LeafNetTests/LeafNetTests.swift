import Foundation
import Testing
@testable import LeafNet

// MARK: - Error mapping

@Test func classifiesTransportErrors() {
    #expect(Net.classify(error: URLError(.notConnectedToInternet), response: nil) == .offline)
    #expect(Net.classify(error: URLError(.networkConnectionLost), response: nil) == .offline)
    #expect(Net.classify(error: URLError(.timedOut), response: nil) == .timedOut)
    #expect(Net.classify(error: URLError(.cannotFindHost), response: nil) == .unreachable)
    #expect(Net.classify(error: URLError(.secureConnectionFailed), response: nil) == .unreachable)
    #expect(Net.isCancelled(URLError(.cancelled)))
}

@Test func classifiesHTTPStatus() {
    let url = URL(string: "https://api.crossref.org/works")!
    func status(_ code: Int) -> NetError? {
        Net.classify(error: nil, response: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
    }
    #expect(status(200) == nil)
    #expect(status(429) == .busy)
    #expect(status(503) == .busy)
    #expect(status(404) == .server(404))
    #expect(Net.classify(error: nil, response: nil) == .badResponse)
}

// MARK: - Crossref parsing

@Test func parsesCrossrefAnswer() throws {
    let json = """
    {"status":"ok","message":{"items":[
      {"DOI":"10.1145/1536414.1536440","title":["Fully homomorphic encryption using ideal lattices"],
       "author":[{"given":"Craig","family":"Gentry"}],"container-title":["STOC '09"],
       "issued":{"date-parts":[[2009,5,31]]}},
      {"DOI":"10.1145/1536414.1536440","title":["Duplicate"]},
      {"DOI":"10.1/x","title":["On <i>LWE</i>\\n   with   errors"],"author":[{"name":"Consortium"}],
       "issued":{"date-parts":[[null]]}},
      {"DOI":"","title":["No DOI"]}
    ]}}
    """
    let hits = try Crossref.parse(Data(json.utf8))
    #expect(hits.count == 2)
    #expect(hits[0].authors == "Gentry")
    #expect(hits[0].year == "2009")
    #expect(hits[0].venue == "STOC '09")
    #expect(hits[1].title == "On LWE with errors")
    #expect(hits[1].authors == "Consortium")
    #expect(hits[1].year == "")
}

@Test func rejectsNonCrossrefAnswers() {
    #expect(throws: (any Error).self) { try Crossref.parse(Data("<html>rate limited</html>".utf8)) }
    #expect(throws: (any Error).self) { try Crossref.parse(Data(#"{"status":"error"}"#.utf8)) }
}

@Test func searchURLEncodesQuery() {
    let url = Crossref.searchURL("gentry & fully homomorphic")
    #expect(url.absoluteString.contains("query.bibliographic=gentry%20%26%20fully%20homomorphic"))
}

// MARK: - Offline behaviour end to end (stubbed, no real network)

final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (URLRequest) -> (Int, Data)? = { _ in nil }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let (code, data) = Self.respond(request) {
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
    override func stopLoading() {}
}

private func stubbedSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubProtocol.self]
    return URLSession(configuration: config)
}

@Suite(.serialized) struct Requests {
    @Test func offlineSearchReportsOffline() async {
        Crossref.session = stubbedSession()
        StubProtocol.respond = { _ in nil }
        let result = await withCheckedContinuation { c in Crossref.search("lwe") { c.resume(returning: $0) } }
        #expect(result == .failure(.offline))
    }

    @Test func rateLimitedSearchReportsBusy() async {
        Crossref.session = stubbedSession()
        StubProtocol.respond = { _ in (429, Data()) }
        let result = await withCheckedContinuation { c in Crossref.search("lwe") { c.resume(returning: $0) } }
        #expect(result == .failure(.busy))
    }

    @Test func bibtexRejectsHTMLLandingPage() async {
        Crossref.session = stubbedSession()
        StubProtocol.respond = { _ in (200, Data("<!doctype html><html>…".utf8)) }
        let result = await withCheckedContinuation { c in Crossref.bibtex(doi: "10.1/x") { c.resume(returning: $0) } }
        #expect(result == .failure(.badResponse))
    }

    @Test func bibtexSucceeds() async {
        Crossref.session = stubbedSession()
        StubProtocol.respond = { request in
            request.value(forHTTPHeaderField: "Accept")?.hasPrefix("application/x-bibtex") == true
                ? (200, Data(" @inproceedings{Gentry_2009, title={Fully}, year={2009}}".utf8)) : (406, Data())
        }
        let result = await withCheckedContinuation { c in Crossref.bibtex(doi: "10.1145/1536414.1536440") { c.resume(returning: $0) } }
        #expect(result == .success("@inproceedings{Gentry_2009, title={Fully}, year={2009}}"))
    }

    @Test func cancelledSearchNeverCallsBack() async throws {
        Crossref.session = stubbedSession()
        StubProtocol.respond = { _ in Thread.sleep(forTimeInterval: 0.3); return (200, Data()) }
        nonisolated(unsafe) var called = false
        let task = Crossref.search("lwe") { _ in called = true }
        task.cancel()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!called)
    }
}

// MARK: - BibTeX helpers

@Test func makesReadableKeys() {
    #expect(BibTools.makeKey(authors: "Gentry", year: "2009", title: "Fully homomorphic encryption") == "Gentry2009Fully")
    #expect(BibTools.makeKey(authors: "Çetin, Doröz", year: "2017", title: "On the hardness of LWE") == "Cetin2017Hardness")
    #expect(BibTools.makeKey(authors: "", year: "", title: "A") == "Anon")
}

@Test func uniqueKeysSkipTakenOnes() {
    let taken: Set = ["Gentry2009Fully", "Gentry2009Fullya"]
    #expect(BibTools.uniqueKey("Gentry2009Fully") { taken.contains($0) } == "Gentry2009Fullyb")
    #expect(BibTools.uniqueKey("Free") { taken.contains($0) } == "Free")
}

@Test func rekeysAndPrettyPrints() {
    let raw = "@inproceedings{Gentry_2009, title={Fully homomorphic encryption, using {ideal} lattices}, author={Gentry, Craig}, year={2009} }"
    let out = BibTools.prettyPrint(BibTools.rekey(raw, to: "Gentry2009Fully"))
    #expect(out == """
    @inproceedings{Gentry2009Fully,
      title={Fully homomorphic encryption, using {ideal} lattices},
      author={Gentry, Craig},
      year={2009}
    }
    """)
}

@Test func findsExistingEntryByDOI() {
    let text = """
    @article{Other, doi = {10.1/other}}
    @inproceedings{Gentry09,
      title = {Fully},
      DOI = "10.1145/1536414.1536440",
    }
    """
    #expect(BibTools.existingKey(forDOI: "https://doi.org/10.1145/1536414.1536440", in: text) == "Gentry09")
    #expect(BibTools.existingKey(forDOI: "10.9/none", in: text) == nil)
    #expect(BibTools.keys(in: text) == ["Other", "Gentry09"])
}

@Test func sanitizesForLaTeX() {
    let entry = """
    @article{Shor1997Polynomial,
      title={100% of {A} \\& B},
      publisher={Society for Industrial & Applied Mathematics (SIAM)},
      url={http://example.org/a&b%20c},
      pages={1484\u{2013}1509}
    }
    """
    #expect(BibTools.sanitize(entry) == """
    @article{Shor1997Polynomial,
      title={100\\% of {A} \\& B},
      publisher={Society for Industrial \\& Applied Mathematics (SIAM)},
      url={http://example.org/a&b%20c},
      pages={1484--1509}
    }
    """)
}

@Test func keysTransliterateLettersWithoutDecomposition() {
    #expect(BibTools.makeKey(authors: "Ødegård, Smith", year: "2021", title: "Ørsted fields") == "Odegard2021Orsted")
    #expect(BibTools.makeKey(authors: "Łukasiewicz", year: "1920", title: "On logic") == "Lukasiewicz1920Logic")
    #expect(BibTools.makeKey(authors: "Weiß", year: "2020", title: "Straße planning") == "Weiss2020Strasse")
    #expect(BibTools.makeKey(authors: "Dvořák", year: "2019", title: "Über alles") == "Dvorak2019Uber")
    #expect(BibTools.makeKey(authors: "Nguyễn", year: "2022", title: "Học máy") == "Nguyen2022Hoc")
}

@Test func escapedQuotesDoNotHideFieldsFromSanitize() {
    let raw = #"@article{Doe_2020, title={Schr\"odinger operators}, url={http://example.org/a?x=1&y=50%25}, DOI={10.1000/xyz}, journal={Physics & Chemistry}, author={M\"uller, J.}, year={2020}}"#
    let entry = BibTools.sanitize(BibTools.prettyPrint(raw))
    #expect(entry == #"""
    @article{Doe_2020,
      title={Schr\"odinger operators},
      url={http://example.org/a?x=1&y=50%25},
      DOI={10.1000/xyz},
      journal={Physics \& Chemistry},
      author={M\"uller, J.},
      year={2020}
    }
    """#)
    // A quoted value at the top level still keeps its commas.
    let quoted = BibTools.prettyPrint(#"@misc{K, title="A, \"B\" and C", year=2020}"#)
    #expect(quoted.contains(#"title="A, \"B\" and C","#))
}
