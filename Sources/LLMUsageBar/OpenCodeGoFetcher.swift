import Foundation

enum OpenCodeGoError: LocalizedError, Equatable {
    case missingKey
    case authenticationRequired
    case notEntitled
    case malformedResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            "No OpenCode Go API key found in Pi or OpenCode."
        case .authenticationRequired:
            "The OpenCode Go API key was rejected or has expired."
        case .notEntitled:
            "This API key isn't covered by an OpenCode Go subscription."
        case .malformedResponse:
            "OpenCode returned an unexpected usage response."
        case let .httpStatus(status):
            "OpenCode usage request failed (HTTP \(status))."
        }
    }
}

protocol OpenCodeUsageFetching: Sendable {
    func fetch() async throws -> OpenCodeSnapshot
}

/// Reads the documented usage endpoint: https://opencode.ai/docs/go/#usage
struct OpenCodeGoFetcher: OpenCodeUsageFetching {
    struct Credential: Equatable {
        let source: String
        let key: String
    }

    typealias Send = @Sendable (URLRequest) async throws -> (Data, Int)

    private static let usageURL = URL(string: "https://opencode.ai/inference/go/v1/usage")!

    private let home: URL
    private let send: Send

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, send: @escaping Send = OpenCodeGoFetcher.liveSend) {
        self.home = home
        self.send = send
    }

    func fetch() async throws -> OpenCodeSnapshot {
        let credentials = Self.credentials(home: self.home)
        guard !credentials.isEmpty else { throw OpenCodeGoError.missingKey }

        var firstError: OpenCodeGoError?
        for credential in credentials {
            var request = URLRequest(url: Self.usageURL)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer \(credential.key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, status) = try await self.send(request)
            switch status {
            case 200:
                return OpenCodeSnapshot(source: credential.source, limits: try Self.parse(data), updatedAt: Date())
            // Pi and OpenCode keep separate keys, so one can expire while the other still works.
            case 401: firstError = firstError ?? .authenticationRequired
            case 403: firstError = firstError ?? .notEntitled
            default: throw OpenCodeGoError.httpStatus(status)
            }
        }
        throw firstError ?? .missingKey
    }

    static func credentials(home: URL) -> [Credential] {
        let sources = [("Pi", ".pi/agent/auth.json"), ("OpenCode", ".local/share/opencode/auth.json")]
        var result: [Credential] = []
        for (source, path) in sources {
            guard let data = try? Data(contentsOf: home.appendingPathComponent(path)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entry = root["opencode-go"] as? [String: Any],
                  let key = (entry["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  // Pi keys may instead be shell commands or environment references; never send those.
                  key.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil,
                  !result.contains(where: { $0.key == key })
            else { continue }
            result.append(Credential(source: source, key: key))
        }
        return result
    }

    static func parse(_ data: Data) throws -> OpenCodeGoLimits {
        struct Response: Decodable {
            struct Meter: Decodable {
                let percent: Double
                let resetsAt: String
            }
            struct Usage: Decodable {
                let rolling: Meter
                let weekly: Meter
                let monthly: Meter
            }
            let usage: Usage
        }
        guard let usage = try? JSONDecoder().decode(Response.self, from: data).usage else {
            throw OpenCodeGoError.malformedResponse
        }
        func window(_ meter: Response.Meter) throws -> RateWindow {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard (0...100).contains(meter.percent),
                  let reset = formatter.date(from: meter.resetsAt) ?? ISO8601DateFormatter().date(from: meter.resetsAt)
            else { throw OpenCodeGoError.malformedResponse }
            return RateWindow(usedPercent: meter.percent, resetAt: reset)
        }
        return try OpenCodeGoLimits(
            fiveHour: window(usage.rolling), weekly: window(usage.weekly), monthly: window(usage.monthly))
    }

    static let liveSend: Send = { request in
        let (data, response) = try await URLSession.shared.data(for: request, delegate: RefuseRedirects())
        guard let http = response as? HTTPURLResponse else { throw OpenCodeGoError.malformedResponse }
        return (data, http.statusCode)
    }

    /// Keeps the API key on the documented host.
    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
