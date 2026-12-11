import Foundation

/// Why a network request did not give a usable answer. Every failure maps to one of these,
/// so the UI can always say something specific instead of hanging or showing nothing.
public enum NetError: Error, Equatable, Sendable {
    case offline            // no network connection at all
    case timedOut           // the service did not answer in time
    case unreachable        // network is up but the service could not be reached
    case busy               // rate-limited or temporarily overloaded (429, 503)
    case server(Int)        // any other HTTP error status
    case badResponse        // answered, but not with what was asked for

    public func message(service: String) -> String {
        switch self {
        case .offline: "You’re offline."
        case .timedOut: "\(service) didn’t answer in time."
        case .unreachable: "Couldn’t reach \(service)."
        case .busy: "\(service) is busy. Try again in a moment."
        case .server(let code): "\(service) returned an error (HTTP \(code))."
        case .badResponse: "\(service) sent an unexpected answer."
        }
    }
}

public enum Net {
    /// Sent with every request. Deliberately generic: no user or machine details.
    public static let userAgent = "Leaf/1.0 (macOS LaTeX editor)"

    /// A private session with short timeouts that fails fast when there is no connection
    /// (`waitsForConnectivity` off), keeps no cookies and stores nothing on disk.
    public static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        if simulateOffline { config.protocolClasses = [OfflineSimulator.self] }
        return URLSession(configuration: config)
    }

    /// `LEAF_SIMULATE_OFFLINE=1` makes every request fail as if the Mac had no connection
    /// (for testing the offline paths without touching the system's network settings).
    public static let simulateOffline = ProcessInfo.processInfo.environment["LEAF_SIMULATE_OFFLINE"] != nil

    public static func isCancelled(_ error: Error?) -> Bool {
        (error as? URLError)?.code == .cancelled
    }

    /// Maps a finished request to an error, or nil when it succeeded with a 2xx status.
    public static func classify(error: Error?, response: URLResponse?) -> NetError? {
        if let error {
            guard let code = (error as? URLError)?.code else { return .unreachable }
            switch code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return .offline
            case .timedOut:
                return .timedOut
            default:
                return .unreachable
            }
        }
        guard let http = response as? HTTPURLResponse else { return .badResponse }
        switch http.statusCode {
        case 200..<300: return nil
        case 429, 503: return .busy
        default: return .server(http.statusCode)
        }
    }
}

/// URLProtocol that fails every request with "not connected to the internet".
public final class OfflineSimulator: URLProtocol {
    override public class func canInit(with request: URLRequest) -> Bool { true }
    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override public func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override public func stopLoading() {}
}
